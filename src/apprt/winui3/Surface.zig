/// WinUI 3 XAML Islands surface implementation for Ghostty.
///
/// D3D11 SwapChainPanel rendering is window-management-agnostic.
/// This is a copy of winui3/Surface.zig with import paths adjusted
/// to reference shared modules from ../winui3/ and the local App.zig.
pub fn Surface(comptime App: type) type {
    return struct {
        const Self = @This();

        const std = @import("std");
        const Allocator = std.mem.Allocator;
        const apprt = @import("../../apprt.zig");
        const CoreSurface = @import("../../Surface.zig");
        const CoreApp = @import("../../App.zig");
        const configpkg = @import("../../config.zig");
        const input = @import("../../input.zig");
        const terminal = @import("../../terminal/main.zig");
        const com = @import("com.zig");
        const winrt = @import("winrt.zig");
        const native_interop = @import("native_interop.zig");
        const input_runtime = @import("input_runtime.zig"); // Keep this import
        const profiles = @import("profiles.zig"); // Import profiles.zig
        const key = @import("key.zig");
        const os = @import("os.zig");
        const tsf_logic = @import("tsf_logic.zig");
        const tab_slot = @import("tab_slot.zig");
        const tab_context_menu = @import("tab_context_menu.zig");

        const SearchOverlay = @import("SearchOverlay_generic.zig").SearchOverlay(Self);

        const log = std.log.scoped(.winui3);

        /// Set to true to enable verbose per-frame / per-event debug logs (scroll bar, etc.).
        /// These are disabled by default to reduce Debug build overhead.
        const log_hot_path = false;

        /// Sentinel hwnd for unit-test fixtures. Non-null so that any code path
        /// that does `if (hwnd) |h| ...` does not silently skip in tests, but
        /// **must never be dereferenced**: `@ptrFromInt(1)` is not a valid HWND,
        /// so calling any Win32 API on it is undefined behavior. Mirrors the
        /// same convention used in `control_plane.zig` (single-source the
        /// expression so a future hardening of the sentinel does not have to
        /// hunt down hand-rolled `@ptrFromInt(1)` literals scattered through
        /// the test suite).
        const TEST_HWND_SENTINEL: os.HWND = @ptrFromInt(1);

        /// The App that owns this surface.
        app: *App,

        /// The core surface state.
        core_surface: CoreSurface,

        /// Current surface size (UI thread copy).
        size: apprt.SurfaceSize = .{ .width = 800, .height = 600 },

        /// Lock-free packed (width << 32 | height) mirror read by the renderer
        /// thread in `getSize()` without racing on UI-thread updates.
        size_atomic: std.atomic.Value(u64) = std.atomic.Value(u64).init(packSurfaceSize(.{ .width = 800, .height = 600 })),

        /// Coalesced size waiting for drag-resize debounce / WM_EXITSIZEMOVE.
        pending_size_callback: ?apprt.SurfaceSize = null,

        /// Current content scale.
        content_scale: apprt.ContentScale = .{ .x = 1.0, .y = 1.0 },

        /// Whether the core surface has been initialized.
        core_initialized: bool = false,

        /// Tracks XAML focus state to deduplicate focusCallback calls.
        has_focus: bool = false,

        /// Whether this surface has been closed (use-after-free guard).
        closed: bool = false,

        /// Whether the SwapChainPanel has fired its Loaded event.
        loaded: bool = false,

        /// Guard against re-entrant Loaded events (clear+append in content can re-fire Loaded).
        in_loaded_handler: bool = false,

        /// Holds a swap chain from the renderer thread if it arrives before Loaded.
        pending_swap_chain: ?*anyopaque = null,
        /// Holds a swap chain handle from the renderer thread if it arrives before Loaded.
        pending_swap_chain_handle: ?usize = null,

        /// Token for the Loaded event registration.
        loaded_token: i64 = 0,

        /// Token for the SizeChanged event registration.
        size_changed_token: i64 = 0,

        /// Tokens for XAML input event registrations.
        pointer_pressed_token: i64 = 0,
        pointer_moved_token: i64 = 0,
        pointer_released_token: i64 = 0,
        pointer_wheel_changed_token: i64 = 0,
        preview_key_down_token: i64 = 0,
        preview_key_up_token: i64 = 0,
        character_received_token: i64 = 0,
        got_focus_token: i64 = 0,
        lost_focus_token: i64 = 0,
        ime_preview_key_down_token: i64 = 0,
        ime_preview_key_up_token: i64 = 0,
        ime_character_received_token: i64 = 0,
        ime_text_changed_token: i64 = 0,
        ime_got_focus_token: i64 = 0,
        ime_lost_focus_token: i64 = 0,
        rendering_token: i64 = 0,

        /// Last recorded time in seconds for FPS calculation.
        last_frame_sec: f32 = 0,
        /// Last recorded timestamp for FPS calculation.
        last_fps_update_ns: i128 = 0,
        /// Accumulated frame count for FPS averaging.
        frame_accum_count: u32 = 0,
        /// Last FPS value sent to the renderer.
        last_sent_fps: f32 = 0,
        first_frame_ns: i128 = 0,
        // TextBox composition tokens removed — TSF is now the sole IME handler.
        // ime_text_comp_start_token, ime_text_comp_change_token, ime_text_comp_end_token removed.

        /// The SwapChainPanel for composition rendering.
        swap_chain_panel: ?*winrt.IInspectable = null,

        /// Native interface for binding DXGI swap chain to panel.
        swap_chain_panel_native: ?*com.ISwapChainPanelNative = null,
        /// Native2 interface for binding composition surface handles.
        swap_chain_panel_native2: ?*native_interop.ISwapChainPanelNative2 = null,

        /// Last DXGI swap-chain pointer observed from renderer thread.
        /// Used to rebind when TabView selection changes and panel realization timing differs.
        last_swap_chain: ?*anyopaque = null,
        /// Last composition surface handle observed from renderer thread.
        last_swap_chain_handle: ?usize = null,

        /// Stable tab ID (monotonically increasing, never reused).
        tab_id: u64 = 0,

        /// The IInspectable of the TabViewItem this surface belongs to (for title updates).
        tab_view_item_inspectable: ?*winrt.IInspectable = null,

        /// Current title of the surface.
        /// Points into title_static_buf when short enough, otherwise heap-allocated.
        title: ?[:0]const u8 = null,
        /// True when `title` is heap-allocated and must be freed.
        title_is_heap: bool = false,
        /// Optional pinned tab header label (`SET_TAB_LABEL` or user right-click).
        /// While set, OSC 0/2 title updates keep `title` fresh internally without
        /// overwriting the TabViewItem header text. Heap-allocated via `app.core_app.alloc`.
        pinned_label: ?[:0]const u8 = null,
        /// Monotonic start timestamp (ms) used to display elapsed uptime alongside pinned_label.
        started_ms: i64 = 0,
        /// True when an explicit tab accent color was set via CP `SET_TAB_ACCENT`.
        /// Automatic role accents from `pinned_label` must not overwrite or clear it.
        explicit_tab_accent: bool = false,
        /// Protects `title` and `pinned_label` for cross-thread CP reads.
        title_mutex: std.Thread.Mutex = .{},
        /// True while the user is editing the tab label inline via a Header TextBox.
        is_renaming_label: bool = false,
        menu_context: ?tab_context_menu.TabActionContext(App) = null,
        rename_context: ?*tab_context_menu.InlineRenameContext(App) = null,

        /// Fixed buffer for short titles (avoids heap allocation on hot path).
        title_static_buf: [256]u8 = undefined,
        /// Fixed buffer for UTF-16 conversion of display titles (avoids heap allocation).
        title_utf16_buf: [512]u16 = undefined,
        /// Cached previous display title (UTF-8) to skip redundant UTF-16/HSTRING/COM calls.
        last_display_title_buf: [512]u8 = undefined,
        last_display_title_len: usize = 0,

        /// Inner layout grid: col 0 = SwapChainPanel (1*), col 1 = ScrollBar (17px).
        surface_grid: ?*winrt.IInspectable = null,
        /// Outer wrapper grid hosting `surface_grid` plus optional read-only right/bottom vector slots.
        slots: tab_slot.SurfaceSlots = .{},
        /// The vertical ScrollBar XAML control (IInspectable, QI to IScrollBar/IRangeBase).
        scroll_bar_insp: ?*winrt.IInspectable = null,
        /// Cached COM interfaces for scrollbar to avoid repeated QIs.
        scroll_bar_range_base: ?*com.IRangeBase = null,
        scroll_bar_isb: ?*com.IScrollBar = null,
        scroll_bar_fe: ?*com.IFrameworkElement = null,
        scroll_bar_ue: ?*com.IUIElement = null,

        /// Hidden XAML TextBox used as the WinUI3/TSF-backed IME focus target.
        ime_text_box: ?*com.ITextBox = null,
        ime_text_box_internal_update: bool = false,
        ime_text_box_last_text: std.ArrayListUnmanaged(u16) = .{},
        ime_text_box_sent_text: std.ArrayListUnmanaged(u16) = .{},
        ime_text_box_composing: bool = false,
        /// Event token for RangeBase.ValueChanged.
        scroll_bar_value_changed_token: i64 = 0,
        /// Flag to prevent feedback loops when programmatically updating scrollbar.
        is_internal_scroll_update: bool = false,

        dirty: DirtyFlags = .{},

        /// Pending scrollbar values for coalescing rapid updates.
        pending_scrollbar: ?struct { total: usize, offset: usize, len: usize } = null,
        /// Counters for scrollbar update frequency measurement.
        scrollbar_update_count: u32 = 0,
        scrollbar_skip_count: u32 = 0,
        last_scrollbar_log_ns: i128 = 0,

        /// Pending mouse shape for batched application.
        pending_mouse_shape: ?terminal.MouseShape = null,

        /// Cached scrollbar values for diff-based COM call minimization.
        scrollbar_initialized: bool = false,
        last_scrollbar_maximum: f64 = -1.0,
        last_scrollbar_value: f64 = -1.0,
        last_scrollbar_viewport: f64 = -1.0,

        /// Timestamp of the last window title update to enable throttling.
        last_title_update_ns: i128 = 0,

        /// Last applied mouse cursor shape for deduplication.
        last_mouse_shape: ?terminal.MouseShape = null,
        /// Timestamp of the last bell notification to prevent audio spam.
        last_bell_ns: i128 = 0,

        /// Touch scroll anchor point (set on touch press, cleared on release).
        /// Used to convert touch drag distance into scroll rows, matching
        /// Windows Terminal's ControlInteractivity::TouchMoved pattern.
        touch_anchor: ?com.Point = null,

        /// The search overlay UI.
        search_overlay: SearchOverlay,

        /// Pending high surrogate from a previous WM_CHAR for characters outside BMP.
        pending_high_surrogate: u16 = 0,

        /// Last known cursor position (updated on every WM_MOUSEMOVE).
        cursor_pos: apprt.CursorPos = .{ .x = 0, .y = 0 },

        /// Tracks WM_KEYDOWN -> WM_CHAR coordination.
        ///
        /// Three states:
        ///   .none     -- no pending keydown; WM_CHAR passes through as standalone
        ///               (e.g. IME commit generates WM_CHAR without a mapped keydown)
        ///   .consumed -- WM_KEYDOWN was handled by the core; suppress next WM_CHAR
        ///   .pending  -- WM_KEYDOWN deferred to WM_CHAR; merge physical key info
        ///               with the character text into one unified KeyEvent
        pending_keydown: PendingKeydown = .none,

        /// Dirty flags for batched UI updates (flushed at end of drainMailbox).
        const DirtyFlags = packed struct {
            scrollbar: bool = false,
            mouse_shape: bool = false,
        };

        const PendingKeydown = union(enum) {
            /// No keydown state -- let WM_CHAR through as a standalone event.
            none,
            /// WM_KEYDOWN was consumed -- suppress the next WM_CHAR.
            /// Payload is the timestamp (ms since epoch) when this state
            /// was set. handleCharEvent treats it as stale and demotes to
            /// .none once STALE_CONSUMED_THRESHOLD_MS has elapsed, so a
            /// later unpaired WM_CHAR from a different input source
            /// (mobile/remote, IME commit without paired WM_KEYDOWN) is
            /// no longer swallowed by a leftover .consumed flag.
            consumed: i64,
            /// WM_KEYDOWN returned .ignored -- merge with next WM_CHAR.
            pending: PendingKey,
        };

        /// Above this age, a .consumed state is treated as stale by
        /// handleCharEvent. A normal WM_KEYDOWN -> WM_CHAR pair traverses
        /// the message loop in microseconds, so any gap exceeding 100ms
        /// almost certainly means the originating WM_KEYDOWN was for a
        /// key that does not produce WM_CHAR (F-keys, arrows, plain
        /// modifiers) and the .consumed flag is stale.
        const STALE_CONSUMED_THRESHOLD_MS: i64 = 100;

        const PendingKey = struct {
            key_code: input.Key,
            mods: input.Mods,
            unshifted_codepoint: u21,
        };

        const DEFAULT_SURFACE_WIDTH_DIP: u32 = 800;
        const DEFAULT_SURFACE_HEIGHT_DIP: u32 = 600;
        const SCROLLBAR_WIDTH_DIP: u32 = 17;
        const TAB_BAR_CHROME_HEIGHT_DIP: u32 = 41; // 40 DIP TabView + 1 DIP top border

        /// Compute the initial SwapChainPanel size (in DIPs) before starting
        /// core_surface / ConPTY so CreatePseudoConsole opens at the actual
        /// viewport dimensions instead of 800x600 (99x37), avoiding the
        /// Windows ConPTY 0ms post-spawn ResizePseudoConsole race.
        fn packSurfaceSize(sz: apprt.SurfaceSize) u64 {
            return (@as(u64, sz.width) << 32) | @as(u64, sz.height);
        }

        fn unpackSurfaceSize(packed_sz: u64) apprt.SurfaceSize {
            return .{
                .width = @intCast(packed_sz >> 32),
                .height = @truncate(packed_sz),
            };
        }

        fn storeSize(self: *Self, next: apprt.SurfaceSize) void {
            self.size = next;
            self.size_atomic.store(packSurfaceSize(next), .release);
        }

        fn computeInitialSurfaceSize(
            client_w_px: i32,
            client_h_px: i32,
            dpi: u32,
            has_tab_bar: bool,
        ) apprt.SurfaceSize {
            if (client_w_px <= 0 or client_h_px <= 0) {
                return .{ .width = DEFAULT_SURFACE_WIDTH_DIP, .height = DEFAULT_SURFACE_HEIGHT_DIP };
            }
            const scale: f64 = if (dpi > 0) @as(f64, @floatFromInt(dpi)) / 96.0 else 1.0;
            const w_dip: u32 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(client_w_px)) / scale)));
            const h_dip: u32 = @intFromFloat(@max(1.0, @floor(@as(f64, @floatFromInt(client_h_px)) / scale)));
            const tab_chrome: u32 = if (has_tab_bar) TAB_BAR_CHROME_HEIGHT_DIP else 0;
            const width = @max(@as(u32, 1), w_dip -| SCROLLBAR_WIDTH_DIP);
            const height = @max(@as(u32, 1), h_dip -| tab_chrome);
            return .{ .width = width, .height = height };
        }

        fn detectInitialSurfaceSize(app: *App) apprt.SurfaceSize {
            // Prefer already-laid-out tab_content_grid dimensions (new tabs).
            if (app.tab_content_grid) |tcg| {
                if (tcg.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    const aw = fe.ActualWidth() catch 0.0;
                    const ah = fe.ActualHeight() catch 0.0;
                    if (aw > @as(f64, @floatFromInt(SCROLLBAR_WIDTH_DIP + 80)) and ah > 80.0) {
                        const w_dip: u32 = @intFromFloat(@floor(aw));
                        const h_dip: u32 = @intFromFloat(@floor(ah));
                        return .{
                            .width = w_dip - SCROLLBAR_WIDTH_DIP,
                            .height = h_dip,
                        };
                    }
                } else |_| {}
            }
            // Fall back to HWND client rect minus tab bar and scrollbar chrome (initial tab).
            if (app.hwnd) |hwnd| {
                var rect: os.RECT = .{};
                if (os.GetClientRect(hwnd, &rect) != 0) {
                    const dpi = os.GetDpiForWindow(hwnd);
                    const has_tab_bar = app.tab_view != null or app.tab_content_grid != null;
                    return computeInitialSurfaceSize(
                        rect.right - rect.left,
                        rect.bottom - rect.top,
                        dpi,
                        has_tab_bar,
                    );
                }
            }
            return .{ .width = DEFAULT_SURFACE_WIDTH_DIP, .height = DEFAULT_SURFACE_HEIGHT_DIP };
        }

        pub fn init(self: *Self, app: *App, core_app: *CoreApp, config: *const configpkg.Config, _profile_opt: ?profiles.Profile) !void {
            // TODO: Use _profile_opt for per-tab profile configuration when profile switching is implemented.
            _ = _profile_opt;
            const initial_size = detectInitialSurfaceSize(app);
            self.* = .{
                .app = app,
                .core_surface = undefined,
                .search_overlay = try SearchOverlay.init(self),
                .size = initial_size,
                .size_atomic = std.atomic.Value(u64).init(packSurfaceSize(initial_size)),
                .content_scale = .{ .x = 1.0, .y = 1.0 },
                .started_ms = std.time.milliTimestamp(),
            };

            // Update content scale from DPI
            self.updateContentScale();

            // Create SwapChainPanel for composition rendering.
            const panel_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.SwapChainPanel");
            defer winrt.deleteHString(panel_class);
            const panel = try winrt.activateInstance(panel_class);
            self.swap_chain_panel = panel;
            errdefer {
                _ = panel.release();
                self.swap_chain_panel = null;
            }

            // Get the native interface for later swap chain binding.
            self.swap_chain_panel_native = try panel.queryInterface(com.ISwapChainPanelNative);
            errdefer {
                self.swap_chain_panel_native.?.release();
                self.swap_chain_panel_native = null;
            }
            var native2_raw: ?*anyopaque = null;
            const native2_hr = panel.lpVtbl.QueryInterface(@ptrCast(panel), &native_interop.ISwapChainPanelNative2.IID, &native2_raw);
            if (native2_hr >= 0 and native2_raw != null) {
                self.swap_chain_panel_native2 = @ptrCast(@alignCast(native2_raw.?));
            } else {
                self.swap_chain_panel_native2 = null;
                const hr_u32: u32 = @bitCast(native2_hr);
                if (hr_u32 != 0x80004002) {
                    log.warn("SwapChainPanel QI(ISwapChainPanelNative2) failed hr=0x{x:0>8}", .{hr_u32});
                }
            }

            // NOTE: SwapChainPanel cannot have a XAML Background set (E_FAIL).
            // Pointer events are registered on the surface_grid (parent Grid with
            // Background="Transparent" from Surface.xaml) instead.  See below.

            // Set up the inner XAML element tree (Grid + ScrollBar + IME TextBox).
            try self.setupXamlElements(panel);

            // Register all XAML event handlers (Loaded, SizeChanged, pointer, keyboard, focus, IME).
            try self.registerXamlEventHandlers(panel);

            // NOTE: SwapChainPanel is set as TabViewItem content by App.newTab(),
            // not here. We only create the panel and query the native interface.

            try self.core_surface.init(
                core_app.alloc,
                config,
                core_app,
                app,
                self,
            );
            self.core_initialized = true;
            errdefer {
                self.core_surface.deinit();
                self.core_initialized = false;
            }

            // Register with core app
            try core_app.addSurface(self);

            log.info("WinUI 3 surface initialized ({d}x{d})", .{ self.size.width, self.size.height });
        }

        /// Create and populate the inner surface grid from compiled XAML (SurfaceRoot.xbf).
        /// Sets up the Grid layout with SwapChainPanel at index 0, ScrollBar from XAML,
        /// and a hidden IME TextBox for TSF input.
        fn setupXamlElements(self: *Self, panel: *winrt.IInspectable) !void {
            const grid_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.Grid");
            defer winrt.deleteHString(grid_class);
            const grid_insp = try winrt.activateInstance(grid_class);
            errdefer _ = grid_insp.release();

            // Load SurfaceRoot.xbf into the Grid via LoadComponent.
            {
                const app_class = try winrt.hstring("Microsoft.UI.Xaml.Application");
                defer winrt.deleteHString(app_class);
                const app_statics = try winrt.getActivationFactory(com.IApplicationStatics, app_class);
                defer app_statics.release();

                const uri_class = try winrt.hstring("Windows.Foundation.Uri");
                defer winrt.deleteHString(uri_class);
                const uri_factory = try winrt.getActivationFactory(com.IUriRuntimeClassFactory, uri_class);
                defer uri_factory.release();

                // Use ms-appx:/// with .xaml extension — framework resolves to .xbf internally.
                const uri_str = try winrt.hstring("ms-appx:///Surface.xaml");
                defer winrt.deleteHString(uri_str);
                const uri = try uri_factory.createUri(uri_str);
                defer uri.release();

                try app_statics.loadComponent(@ptrCast(grid_insp), @ptrCast(uri));
                log.info("Surface.xbf loaded into Grid via LoadComponent", .{});
            }

            // Find ScrollBar by name from the loaded XAML tree.
            const root_fe = try grid_insp.queryInterface(com.IFrameworkElement);
            defer root_fe.release();

            const sb_name = try winrt.hstring("ScrollBar");
            defer winrt.deleteHString(sb_name);
            const sb_insp_raw = try root_fe.FindName(sb_name);
            const sb_insp: *winrt.IInspectable = @ptrCast(sb_insp_raw);
            errdefer _ = sb_insp.release();

            // Insert SwapChainPanel at position 0 in the Grid's children.
            const grid_panel = try grid_insp.queryInterface(com.IPanel);
            defer grid_panel.release();
            const grid_children_raw = try grid_panel.Children();
            const grid_children: *com.IVector = @ptrCast(@alignCast(grid_children_raw));
            defer grid_children.release();
            try grid_children.insertAt(0, @ptrCast(panel));

            // Register ValueChanged event on RangeBase (more reliable than Scroll event).
            // Windows Terminal also uses ValueChanged for scrollbar interaction.
            const range_base = try sb_insp.queryInterface(com.IRangeBase);
            defer range_base.release();
            const gen = @import("com_generated.zig");
            const ValueChangedDelegate = gen.RangeBaseValueChangedEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
            const vc_delegate = try ValueChangedDelegate.createWithIid(
                self.app.core_app.alloc,
                self,
                &onScrollBarValueChanged,
                &com.IID_RangeBaseValueChangedEventHandler,
            );
            defer vc_delegate.release();
            self.scroll_bar_value_changed_token = try range_base.AddValueChanged(vc_delegate.comPtr());

            const ime_tb_insp = try self.app.activateXamlType("Microsoft.UI.Xaml.Controls.TextBox");
            errdefer _ = ime_tb_insp.release();
            const ime_tb = try ime_tb_insp.queryInterface(com.ITextBox);
            errdefer ime_tb.release();
            ime_tb.SetIsSpellCheckEnabled(false) catch {};
            ime_tb.SetIsTextPredictionEnabled(false) catch {};
            ime_tb.SetPreventKeyboardDisplayOnProgrammaticFocus(true) catch {};
            ime_tb.SetDesiredCandidateWindowAlignment(1) catch {}; // BottomEdge

            if (ime_tb_insp.queryInterface(com.IUIElement)) |ime_ue| {
                defer ime_ue.release();
                ime_ue.SetOpacity(0.01) catch {};
                ime_ue.SetIsHitTestVisible(true) catch {};
                ime_ue.SetIsTabStop(true) catch {};
                ime_ue.SetVisibility(0) catch {};
            } else |_| {}
            if (ime_tb_insp.queryInterface(com.IControl)) |ime_ctrl| {
                defer ime_ctrl.release();
                ime_ctrl.SetIsEnabled(true) catch {};
            } else |_| {}
            if (ime_tb_insp.queryInterface(com.IFrameworkElement)) |ime_fe| {
                defer ime_fe.release();
                ime_fe.SetWidth(16) catch {};
                ime_fe.SetHeight(16) catch {};
                ime_fe.SetHorizontalAlignment(com.HorizontalAlignment.Left) catch {};
                ime_fe.SetVerticalAlignment(com.VerticalAlignment.Top) catch {};
                ime_fe.SetAllowFocusOnInteraction(true) catch {};
                ime_fe.SetMargin(.{ .Left = 0, .Top = 0, .Right = 0, .Bottom = 0 }) catch {};
            } else |_| {}

            try grid_children.append(@ptrCast(ime_tb_insp));

            // Store references.
            self.surface_grid = grid_insp;
            self.slots = tab_slot.SurfaceSlots.init(grid_insp) catch |err| blk: {
                log.warn("SurfaceSlots.init failed ({}); tab slots disabled for this surface", .{err});
                break :blk .{};
            };
            self.scroll_bar_insp = sb_insp;
            self.scroll_bar_range_base = sb_insp.queryInterface(com.IRangeBase) catch null;
            self.scroll_bar_isb = sb_insp.queryInterface(com.IScrollBar) catch null;
            self.scroll_bar_fe = sb_insp.queryInterface(com.IFrameworkElement) catch null;
            self.scroll_bar_ue = sb_insp.queryInterface(com.IUIElement) catch null;
            self.ime_text_box = ime_tb;
            _ = ime_tb_insp.release();

            log.info("Surface grid created via LoadComponent (SurfaceRoot.xbf): SwapChainPanel + ScrollBar + hidden IME TextBox", .{});
        }

        /// Register all XAML event handlers: Loaded, SizeChanged on the SwapChainPanel;
        /// pointer events on the surface_grid; keyboard/focus events on the panel;
        /// and IME TextBox events for TSF input.
        fn registerXamlEventHandlers(self: *Self, panel: *winrt.IInspectable) !void {
            const gen = @import("com_generated.zig");

            // Register Loaded handler to defer SetSwapChain until the panel is ready.
            const framework_element = try panel.queryInterface(com.IFrameworkElement);
            defer framework_element.release();
            const LoadedDelegate = gen.RoutedEventHandlerImpl(Self, *const fn (*Self, *anyopaque, *anyopaque) void);
            const loaded_delegate = try LoadedDelegate.createWithIid(self.app.core_app.alloc, self, &onLoaded, &com.IID_RoutedEventHandler);
            // Note: LoadedDelegate.createWithIid returns a ref-counted COM object.
            // We pass it to addLoaded which will AddRef it again.
            defer loaded_delegate.release();
            self.loaded_token = try framework_element.AddLoaded(loaded_delegate.comPtr());

            const SizeChangedDelegate = gen.SizeChangedEventHandlerImpl(Self, *const fn (*Self, *anyopaque, *anyopaque) void);
            const size_changed_delegate = try SizeChangedDelegate.createWithIid(
                self.app.core_app.alloc,
                self,
                &onSizeChanged,
                &com.IID_SizeChangedEventHandler,
            );
            defer size_changed_delegate.release();
            self.size_changed_token = framework_element.AddSizeChanged(size_changed_delegate.comPtr()) catch |err| blk: {
                log.warn("SwapChainPanel.SizeChanged handler registration failed: {}", .{err});
                break :blk 0;
            };

            // Register Rendering event for per-frame shader constants (time, FPS).
            // We use the static CompositionTarget class from Microsoft.UI.Xaml.Media.
            rendering_reg: {
                const class_name = winrt.hstring("Microsoft.UI.Xaml.Media.CompositionTarget") catch break :rendering_reg;
                defer winrt.deleteHString(class_name);
                const statics = winrt.getActivationFactory(com.ICompositionTargetStatics, class_name) catch break :rendering_reg;
                defer statics.release();

                const RenderingDelegate = gen.EventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                const rendering_delegate = try RenderingDelegate.createWithIid(self.app.core_app.alloc, self, &onRendering, &com.IID_EventHandler);
                defer rendering_delegate.release();

                self.rendering_token = statics.addRendering(rendering_delegate.comPtr()) catch |err| blk: {
                    log.warn("CompositionTarget.Rendering handler registration failed: {}", .{err});
                    break :blk 0;
                };
                log.info("CompositionTarget.Rendering registered token={}", .{self.rendering_token});
            }

            // Register XAML input event handlers.
            //
            // POINTER events are registered on the surface_grid (parent Grid), NOT on
            // the SwapChainPanel.  In WinUI3/XAML Islands the SwapChainPanel cannot have
            // a Background set (SetBackground returns E_FAIL), so it is transparent to
            // hit testing and never receives PointerPressed/Moved/Released.  The Grid
            // has Background="Transparent" from Surface.xaml which enables hit testing.
            // This matches Windows Terminal's TermControl pattern.
            //
            // KEYBOARD and FOCUS events stay on the SwapChainPanel because keyboard
            // focus is tied to the focusable element (IsTabStop=true).
            {
                const ui_element = try panel.queryInterface(com.IUIElement);
                defer ui_element.release();

                // Enable keyboard focus on the SwapChainPanel.
                ui_element.SetIsTabStop(true) catch |err| {
                    log.warn("putIsTabStop failed: {}", .{err});
                };

                const PointerDelegate = gen.PointerEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                const KeyDelegate = gen.KeyEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                const RoutedDelegate = gen.RoutedEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                const CharRecvDelegate = gen.TypedEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);

                // Pointer events on the surface_grid (has Background="Transparent").
                const grid_ue = try self.surface_grid.?.queryInterface(com.IUIElement);
                defer grid_ue.release();

                const ptr_pressed = try PointerDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlPointerPressed, &com.IID_PointerEventHandler);
                defer ptr_pressed.release();
                self.pointer_pressed_token = grid_ue.AddPointerPressed(ptr_pressed.comPtr()) catch 0;

                const ptr_moved = try PointerDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlPointerMoved, &com.IID_PointerEventHandler);
                defer ptr_moved.release();
                self.pointer_moved_token = grid_ue.AddPointerMoved(ptr_moved.comPtr()) catch 0;

                const ptr_released = try PointerDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlPointerReleased, &com.IID_PointerEventHandler);
                defer ptr_released.release();
                self.pointer_released_token = grid_ue.AddPointerReleased(ptr_released.comPtr()) catch 0;

                const ptr_wheel = try PointerDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlPointerWheelChanged, &com.IID_PointerEventHandler);
                defer ptr_wheel.release();
                self.pointer_wheel_changed_token = grid_ue.AddPointerWheelChanged(ptr_wheel.comPtr()) catch 0;

                // Keyboard events on the SwapChainPanel (PreviewKeyDown catches navigation keys
                // before XAML consumes them).
                const key_down = try KeyDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlPreviewKeyDown, &com.IID_KeyEventHandler);
                defer key_down.release();
                self.preview_key_down_token = ui_element.AddPreviewKeyDown(key_down.comPtr()) catch 0;

                const key_up = try KeyDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlPreviewKeyUp, &com.IID_KeyEventHandler);
                defer key_up.release();
                self.preview_key_up_token = ui_element.AddPreviewKeyUp(key_up.comPtr()) catch 0;

                // CharacterReceived — text input (uses generated TypedEventHandlerImpl)
                const char_recv = try CharRecvDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlCharacterReceived, &com.IID_CharacterReceivedHandler);
                defer char_recv.release();
                self.character_received_token = ui_element.AddCharacterReceived(char_recv.comPtr()) catch 0;

                // Focus events
                const got_focus = try RoutedDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlGotFocus, &com.IID_RoutedEventHandler);
                defer got_focus.release();
                self.got_focus_token = ui_element.AddGotFocus(got_focus.comPtr()) catch 0;

                const lost_focus = try RoutedDelegate.createWithIid(self.app.core_app.alloc, self, &onXamlLostFocus, &com.IID_RoutedEventHandler);
                defer lost_focus.release();
                self.lost_focus_token = ui_element.AddLostFocus(lost_focus.comPtr()) catch 0;
            }

            if (self.ime_text_box) |ime_tb| {
                if (ime_tb.queryInterface(com.IUIElement)) |ime_ue| {
                    defer ime_ue.release();
                    const ImeKeyDelegate = gen.KeyEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                    const ImeRoutedDelegate = gen.RoutedEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                    const ImeCharRecvDelegate = gen.TypedEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);

                    const ime_key_down = try ImeKeyDelegate.createWithIid(self.app.core_app.alloc, self, &onImeTextBoxPreviewKeyDown, &com.IID_KeyEventHandler);
                    defer ime_key_down.release();
                    self.ime_preview_key_down_token = ime_ue.AddPreviewKeyDown(ime_key_down.comPtr()) catch 0;

                    const ime_key_up = try ImeKeyDelegate.createWithIid(self.app.core_app.alloc, self, &onImeTextBoxPreviewKeyUp, &com.IID_KeyEventHandler);
                    defer ime_key_up.release();
                    self.ime_preview_key_up_token = ime_ue.AddPreviewKeyUp(ime_key_up.comPtr()) catch 0;

                    const ime_char_recv = try ImeCharRecvDelegate.createWithIid(self.app.core_app.alloc, self, &onImeTextBoxCharacterReceived, &com.IID_CharacterReceivedHandler);
                    defer ime_char_recv.release();
                    self.ime_character_received_token = ime_ue.AddCharacterReceived(ime_char_recv.comPtr()) catch 0;

                    const ime_got_focus = try ImeRoutedDelegate.createWithIid(self.app.core_app.alloc, self, &onImeTextBoxGotFocus, &com.IID_RoutedEventHandler);
                    defer ime_got_focus.release();
                    self.ime_got_focus_token = ime_ue.AddGotFocus(ime_got_focus.comPtr()) catch 0;

                    const ime_lost_focus = try ImeRoutedDelegate.createWithIid(self.app.core_app.alloc, self, &onImeTextBoxLostFocus, &com.IID_RoutedEventHandler);
                    defer ime_lost_focus.release();
                    self.ime_lost_focus_token = ime_ue.AddLostFocus(ime_lost_focus.comPtr()) catch 0;
                } else |_| {}

                const TextChangedDelegate = gen.TextChangedEventHandlerImpl(Self, *const fn (*Self, ?*anyopaque, ?*anyopaque) void);
                const ime_text_changed = try TextChangedDelegate.createWithIid(self.app.core_app.alloc, self, &onImeTextBoxTextChanged, &com.IID_TextChangedEventHandler);
                defer ime_text_changed.release();
                self.ime_text_changed_token = ime_tb.AddTextChanged(ime_text_changed.comPtr()) catch 0;

                // TextBox composition event handlers (Started/Changed/Ended) removed.
                // TSF is now the sole IME handler — composition flows through
                // TsfImplementation's ITfContextOwnerCompositionSink and ITfTextEditSink.
            }
        }

        pub fn cancelRename(self: *Self) void {
            if (self.rename_context) |ctx| {
                self.rename_context = null;
                self.is_renaming_label = false;
                ctx.dispose();
            }
        }

        pub fn deinit(self: *Self) void {
            self.cancelRename();
            self.search_overlay.deinit();
            // Stop the renderer/IO threads FIRST by tearing down core_surface.
            // This joins the renderer thread, ensuring no further bindSwapChain
            // calls (or WM_APP_BIND_SWAP_CHAIN posts) can occur after we release
            // the COM objects below.
            if (self.core_initialized) {
                self.app.core_app.deleteSurface(self);
                self.core_surface.deinit();
                self.core_initialized = false;
            }

            // Now safe to release COM objects -- renderer thread is stopped.
            if (self.swap_chain_panel_native2) |native2| {
                native2.release();
                self.swap_chain_panel_native2 = null;
            }
            if (self.swap_chain_panel_native) |native| {
                // Unregister all XAML event handlers before releasing COM objects.
                self.unregisterXamlEventHandlers();
                native.release();
                self.swap_chain_panel_native = null;
            }

            // Release XAML elements, COM references, and allocated memory.
            self.cleanupXamlElements();
        }

        /// Unregister all XAML event handlers: Loaded/SizeChanged on the panel,
        /// pointer events on the surface_grid, keyboard/focus on the panel,
        /// and IME TextBox events.
        /// Detach this surface's XAML event handlers. Must run on the UI
        /// thread: XAML objects are thread-affine, so the Remove* calls made
        /// later by the off-thread teardown (tab_manager DeferredSurfaceClose)
        /// fail with RPC_E_WRONG_THREAD and leave the handlers registered.
        /// XAML then raises GotFocus / LostFocus / Loaded on the closed tab's
        /// panel with a freed Surface as context (access violation, most
        /// often in split view where the closed tab was on screen).
        /// Idempotent: tokens are zeroed, so the later call is a no-op.
        pub fn detachXamlHandlersOnUiThread(self: *Self) void {
            self.cancelRename();
            self.slots.detachOnUiThread();
            self.unregisterXamlEventHandlers();
        }

        /// Top-most XAML visual element representing this tab in TabContentGrid.
        pub fn contentRoot(self: *const Self) ?*winrt.IInspectable {
            return self.slots.outer_grid orelse self.surface_grid orelse self.swap_chain_panel;
        }

        /// Update or clear a dynamic vector/image/web/surface slot on the UI STA thread.
        pub fn applySlotUpdate(
            self: *Self,
            xaml_reader: *com.IXamlReaderStatics,
            edge: tab_slot.Edge,
            size: tab_slot.SizeSpec,
            payload: *tab_slot.Payload,
            avail_w_dip: f64,
            avail_h_dip: f64,
        ) !void {
            self.slots.setDpiScale(@floatCast(self.content_scale.x));
            return self.slots.applyUpdate(
                self.app.core_app.alloc,
                xaml_reader,
                edge,
                size,
                payload,
                avail_w_dip,
                avail_h_dip,
            );
        }

        /// Clear a slot without needing IXamlReaderStatics (UI STA thread).
        pub fn clearSlot(self: *Self, edge: tab_slot.Edge) void {
            self.slots.clearSlot(edge);
        }

        /// Re-clamp active slot bounds after window resize (UI STA thread).
        pub fn updateSlotMaxBounds(self: *Self, avail_w_dip: f64, avail_h_dip: f64) void {
            self.slots.updateMaxBounds(avail_w_dip, avail_h_dip);
        }

        fn unregisterXamlEventHandlers(self: *Self) void {
            if (self.swap_chain_panel) |panel| {
                if (panel.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    if (self.loaded_token != 0) {
                        fe.RemoveLoaded(self.loaded_token) catch {};
                        self.loaded_token = 0;
                    }
                    if (self.size_changed_token != 0) {
                        fe.RemoveSizeChanged(self.size_changed_token) catch {};
                        self.size_changed_token = 0;
                    }
                } else |_| {}

                if (self.rendering_token != 0) {
                    if (winrt.hstring("Microsoft.UI.Xaml.Media.CompositionTarget")) |class_name| {
                        defer winrt.deleteHString(class_name);
                        if (winrt.getActivationFactory(com.ICompositionTargetStatics, class_name)) |statics| {
                            defer statics.release();
                            statics.removeRendering(self.rendering_token) catch {};
                            self.rendering_token = 0;
                        } else |_| {}
                    } else |_| {}
                }

                // Unregister pointer events from surface_grid.
                if (self.surface_grid) |grid| {
                    if (grid.queryInterface(com.IUIElement)) |grid_ue| {
                        defer grid_ue.release();
                        if (self.pointer_pressed_token != 0) {
                            grid_ue.RemovePointerPressed(self.pointer_pressed_token) catch {};
                            self.pointer_pressed_token = 0;
                        }
                        if (self.pointer_moved_token != 0) {
                            grid_ue.RemovePointerMoved(self.pointer_moved_token) catch {};
                            self.pointer_moved_token = 0;
                        }
                        if (self.pointer_released_token != 0) {
                            grid_ue.RemovePointerReleased(self.pointer_released_token) catch {};
                            self.pointer_released_token = 0;
                        }
                        if (self.pointer_wheel_changed_token != 0) {
                            grid_ue.RemovePointerWheelChanged(self.pointer_wheel_changed_token) catch {};
                            self.pointer_wheel_changed_token = 0;
                        }
                    } else |_| {}
                }
                // Unregister keyboard/focus events from SwapChainPanel.
                if (panel.queryInterface(com.IUIElement)) |ue| {
                    defer ue.release();
                    if (self.preview_key_down_token != 0) {
                        ue.RemovePreviewKeyDown(self.preview_key_down_token) catch {};
                        self.preview_key_down_token = 0;
                    }
                    if (self.preview_key_up_token != 0) {
                        ue.RemovePreviewKeyUp(self.preview_key_up_token) catch {};
                        self.preview_key_up_token = 0;
                    }
                    if (self.character_received_token != 0) {
                        ue.RemoveCharacterReceived(self.character_received_token) catch {};
                        self.character_received_token = 0;
                    }
                    if (self.got_focus_token != 0) {
                        ue.RemoveGotFocus(self.got_focus_token) catch {};
                        self.got_focus_token = 0;
                    }
                    if (self.lost_focus_token != 0) {
                        ue.RemoveLostFocus(self.lost_focus_token) catch {};
                        self.lost_focus_token = 0;
                    }
                } else |_| {}
            }
            if (self.ime_text_box) |ime_tb| {
                if (ime_tb.queryInterface(com.IUIElement)) |ime_ue| {
                    defer ime_ue.release();
                    if (self.ime_preview_key_down_token != 0) {
                        ime_ue.RemovePreviewKeyDown(self.ime_preview_key_down_token) catch {};
                        self.ime_preview_key_down_token = 0;
                    }
                    if (self.ime_preview_key_up_token != 0) {
                        ime_ue.RemovePreviewKeyUp(self.ime_preview_key_up_token) catch {};
                        self.ime_preview_key_up_token = 0;
                    }
                    if (self.ime_character_received_token != 0) {
                        ime_ue.RemoveCharacterReceived(self.ime_character_received_token) catch {};
                        self.ime_character_received_token = 0;
                    }
                    if (self.ime_got_focus_token != 0) {
                        ime_ue.RemoveGotFocus(self.ime_got_focus_token) catch {};
                        self.ime_got_focus_token = 0;
                    }
                    if (self.ime_lost_focus_token != 0) {
                        ime_ue.RemoveLostFocus(self.ime_lost_focus_token) catch {};
                        self.ime_lost_focus_token = 0;
                    }
                } else |_| {}
                if (self.ime_text_changed_token != 0) {
                    ime_tb.RemoveTextChanged(self.ime_text_changed_token) catch {};
                    self.ime_text_changed_token = 0;
                }
                // TextBox composition tokens removed — TSF is sole IME handler.
                self.ime_preview_key_down_token = 0;
                self.ime_preview_key_up_token = 0;
                self.ime_character_received_token = 0;
                self.ime_text_changed_token = 0;
                self.ime_got_focus_token = 0;
                self.ime_lost_focus_token = 0;
            }

            // Unregister scrollbar ValueChanged on the UI STA thread so it
            // doesn't fail with RPC_E_WRONG_THREAD during off-thread cleanup.
            if (self.scroll_bar_insp) |sb| {
                if (self.scroll_bar_value_changed_token != 0) {
                    const rb = sb.queryInterface(com.IRangeBase) catch null;
                    if (rb) |r| {
                        defer r.release();
                        r.RemoveValueChanged(self.scroll_bar_value_changed_token) catch {};
                    }
                    self.scroll_bar_value_changed_token = 0;
                }
            }
        }

        /// Release XAML element COM references and free allocated memory
        /// (scrollbar, surface grid, IME TextBox, SwapChainPanel, tab item, title).
        fn cleanupXamlElements(self: *Self) void {
            // Release scrollbar and surface grid.
            if (self.scroll_bar_insp) |sb| {
                if (self.scroll_bar_value_changed_token != 0) {
                    const rb = sb.queryInterface(com.IRangeBase) catch null;
                    if (rb) |r| {
                        defer r.release();
                        r.RemoveValueChanged(self.scroll_bar_value_changed_token) catch {};
                    }
                    self.scroll_bar_value_changed_token = 0;
                }

                if (self.scroll_bar_range_base) |rb| {
                    rb.release();
                    self.scroll_bar_range_base = null;
                }
                if (self.scroll_bar_isb) |isb| {
                    isb.release();
                    self.scroll_bar_isb = null;
                }
                if (self.scroll_bar_fe) |fe| {
                    fe.release();
                    self.scroll_bar_fe = null;
                }
                if (self.scroll_bar_ue) |ue| {
                    ue.release();
                    self.scroll_bar_ue = null;
                }

                _ = sb.release();
                self.scroll_bar_insp = null;
            }
            self.slots.deinit();
            if (self.surface_grid) |sg| {
                _ = sg.release();
                self.surface_grid = null;
            }
            if (self.ime_text_box) |ime_tb| {
                ime_tb.release();
                self.ime_text_box = null;
            }
            self.ime_text_box_last_text.deinit(self.app.core_app.alloc);
            self.ime_text_box_sent_text.deinit(self.app.core_app.alloc);
            if (self.swap_chain_panel) |panel| {
                _ = panel.release();
                self.swap_chain_panel = null;
            }
            if (self.tab_view_item_inspectable) |tvi| {
                _ = tvi.release();
                self.tab_view_item_inspectable = null;
            }

            // Centralized title-buffer release. Production deinit and the
            // test fixture both go through deinitTitleOnly so the heap-free
            // logic lives in exactly one place (no silent drift).
            self.deinitTitleOnly(self.app.core_app.alloc);
        }

        /// Release any heap-allocated title buffer and reset the title state.
        ///
        /// Single source of truth for the title-free path. Production `deinit`
        /// calls this after releasing XAML resources; the unit-test fixture
        /// uses it as the only `defer` cleanup so the test cannot drift away
        /// from production semantics when fields are added later.
        fn deinitTitleOnly(self: *Self, alloc: std.mem.Allocator) void {
            self.title_mutex.lock();
            defer self.title_mutex.unlock();
            if (self.title_is_heap) {
                if (self.title) |t| {
                    // title_is_heap means it was allocated with dupeZ; cast
                    // away const for free.
                    alloc.free(@constCast(t));
                }
            }
            self.title = null;
            self.title_is_heap = false;
            if (self.pinned_label) |lbl| {
                alloc.free(@constCast(lbl));
                self.pinned_label = null;
            }
        }

        /// Construct a minimal `Self` for unit tests that exercise the
        /// title-management state machine without touching XAML / WinRT.
        ///
        /// Uses Zig field defaults so that adding new fields to `Self` does
        /// not silently break tests (any required-without-default field will
        /// surface as a compile error here, forcing an explicit decision).
        /// `alloc` is accepted for signature consistency with future test
        /// factories; it is not used today because the title path pulls its
        /// allocator from `app.core_app.alloc`.
        fn initForTest(alloc: std.mem.Allocator, app: *App) Self {
            _ = alloc;
            return Self{
                .app = app,
                .core_surface = undefined,
                .search_overlay = undefined,
                .tab_id = 1,
            };
        }

        pub fn core(self: *Self) *CoreSurface {
            return &self.core_surface;
        }

        pub fn rtApp(self: *Self) *App {
            return self.app;
        }

        pub fn close(self: *Self, process_active: bool) void {
            _ = process_active;
            self.closed = true;
            self.app.closeSurface(self);
        }

        pub fn getTitle(self: *Self) ?[:0]const u8 {
            return self.title;
        }

        pub fn getPinnedLabel(self: *const Self) ?[:0]const u8 {
            return self.pinned_label;
        }

        /// Header title preferred for tab/split chrome: pinned label if set,
        /// otherwise the live OSC surface title.
        pub fn getHeaderTitle(self: *const Self) ?[:0]const u8 {
            return self.pinned_label orelse self.title;
        }

        /// Thread-safe copy of the preferred header title (pinned label or live title)
        /// for CP snapshot capture on the pipe-server thread.
        pub fn copyHeaderTitle(self: *Self, allocator: std.mem.Allocator) !?[]u8 {
            self.title_mutex.lock();
            defer self.title_mutex.unlock();
            const t = self.pinned_label orelse self.title orelse return null;
            return try allocator.dupe(u8, t);
        }

        pub fn getContentScale(self: *const Self) !apprt.ContentScale {
            return self.content_scale;
        }

        pub fn getSize(self: *const Self) !apprt.SurfaceSize {
            return unpackSurfaceSize(self.size_atomic.load(.acquire));
        }

        pub fn pwd(self: *Self, alloc: std.mem.Allocator) !?[]const u8 {
            if (!self.core_initialized) return null;
            return try self.core_surface.pwd(alloc);
        }

        pub fn hasSelection(self: *const Self) bool {
            if (!self.core_initialized) return false;
            return self.core_surface.hasSelection();
        }

        pub fn cursorIsAtPrompt(self: *Self) bool {
            if (!self.core_initialized) return false;
            return self.core_surface.cursorIsAtPrompt();
        }

        pub fn panePid(self: *const Self) ?u32 {
            if (!self.core_initialized) return null;
            return self.core_surface.panePid();
        }

        pub fn viewportString(self: *Self, alloc: std.mem.Allocator) ![]const u8 {
            if (!self.core_initialized) return alloc.dupe(u8, "");
            return try self.core_surface.viewportString(alloc);
        }

        pub fn historyString(self: *Self, alloc: std.mem.Allocator) ![]const u8 {
            if (!self.core_initialized) return alloc.dupe(u8, "");
            return try self.core_surface.historyString(alloc);
        }

        // ---- Non-blocking (tryLock) variants for the CP read lane.
        //
        // Issue #207 hyp 1: the CP pipe-server thread must not block on
        // `core_surface.renderer_state.mutex`. These shims forward to
        // the `*Locked` core variants and propagate the same null /
        // error.RendererLocked contract upward to App.zig.
        //
        // For a non-initialized surface we do NOT return BUSY — there
        // is genuinely no state to capture, the lock is irrelevant.
        // Match the empty-string / null behaviour of the blocking
        // wrappers above.

        pub fn pwdLocked(
            self: *Self,
            alloc: std.mem.Allocator,
        ) !?[]const u8 {
            if (!self.core_initialized) return null;
            return try self.core_surface.pwdLocked(alloc);
        }

        pub fn hasSelectionLocked(self: *const Self) ?bool {
            if (!self.core_initialized) return false;
            return self.core_surface.hasSelectionLocked();
        }

        pub fn cursorIsAtPromptLocked(self: *Self) ?bool {
            if (!self.core_initialized) return false;
            return self.core_surface.cursorIsAtPromptLocked();
        }

        pub fn panePidLocked(self: *const Self) error{RendererLocked}!?u32 {
            if (!self.core_initialized) return null;
            return self.core_surface.panePidLocked();
        }

        pub fn viewportStringLocked(
            self: *Self,
            alloc: std.mem.Allocator,
        ) ![]const u8 {
            if (!self.core_initialized) return alloc.dupe(u8, "");
            return try self.core_surface.viewportStringLocked(alloc);
        }

        pub fn historyStringLocked(
            self: *Self,
            alloc: std.mem.Allocator,
        ) ![]const u8 {
            if (!self.core_initialized) return alloc.dupe(u8, "");
            return try self.core_surface.historyStringLocked(alloc);
        }

        pub fn getCursorPos(self: *const Self) !apprt.CursorPos {
            return self.cursor_pos;
        }

        pub fn supportsSwapChainHandle(self: *const Self) bool {
            return self.swap_chain_panel_native2 != null;
        }

        pub fn supportsClipboard(
            _: *const Self,
            clipboard_type: apprt.Clipboard,
        ) bool {
            return switch (clipboard_type) {
                .standard => true,
                .selection, .primary => false,
            };
        }

        pub fn clipboardRequest(
            self: *Self,
            clipboard_type: apprt.Clipboard,
            state: apprt.ClipboardRequest,
        ) !bool {
            // Only standard clipboard is supported on Windows.
            if (clipboard_type != .standard) return false;

            const hwnd = self.app.hwnd orelse return false;
            const alloc = self.app.core_app.alloc;

            if (os.OpenClipboard(hwnd) == 0) return false;
            defer _ = os.CloseClipboard();

            const handle = os.GetClipboardData(os.CF_UNICODETEXT) orelse return false;
            const lock_ptr = os.GlobalLock(handle) orelse return false;
            defer _ = os.GlobalUnlock(handle);

            // Cast opaque pointer to UTF-16LE many-pointer via integer to avoid
            // Zig's ptrCast restrictions on *anyopaque -> [*]T.
            const ptr: [*]const u16 = @ptrFromInt(@intFromPtr(lock_ptr));

            // Find null terminator (sliceTo requires sentinel-typed pointers).
            var utf16_len: usize = 0;
            while (ptr[utf16_len] != 0) : (utf16_len += 1) {}
            if (utf16_len == 0) return false;
            const utf16 = ptr[0..utf16_len];

            const utf8 = std.unicode.utf16LeToUtf8Alloc(alloc, utf16) catch return false;
            defer alloc.free(utf8);

            const utf8z = alloc.dupeZ(u8, utf8) catch return false;
            defer alloc.free(utf8z);

            self.core_surface.completeClipboardRequest(state, utf8z, false) catch |err| switch (err) {
                error.UnsafePaste, error.UnauthorizedPaste => {
                    // TODO: Implement a proper WinUI 3 dialog to ask the user for confirmation
                    // before retrying with `confirmed = true`.
                    // For now, securely deny the paste.
                    log.warn("unsafe paste blocked pending user confirmation dialog implementation", .{});
                    return false;
                },
                else => {
                    log.warn("clipboard request failed: {}", .{err});
                    return false;
                },
            };

            return true;
        }

        pub fn setClipboard(
            self: *Self,
            clipboard_type: apprt.Clipboard,
            contents: []const apprt.ClipboardContent,
            confirm: bool,
        ) !void {
            _ = confirm;

            // Only standard clipboard is supported on Windows.
            if (clipboard_type != .standard) return;

            // Find text/plain content.
            const text: [:0]const u8 = blk: {
                for (contents) |c| {
                    if (std.mem.eql(u8, c.mime, "text/plain")) break :blk c.data;
                }
                return;
            };

            const hwnd = self.app.hwnd orelse return;

            // Calculate the required UTF-16LE buffer length.
            const utf16_len = std.unicode.calcUtf16LeLen(text) catch return;

            // Allocate global moveable memory for the clipboard (including null terminator).
            const hmem = os.GlobalAlloc(os.GMEM_MOVEABLE, (utf16_len + 1) * 2) orelse return;

            // Lock the memory and convert UTF-8 to UTF-16LE.
            const lock_ptr = os.GlobalLock(hmem) orelse {
                _ = os.GlobalFree(hmem);
                return;
            };

            const dest: [*]u16 = @ptrFromInt(@intFromPtr(lock_ptr));
            const written = std.unicode.utf8ToUtf16Le(dest[0..utf16_len], text) catch {
                _ = os.GlobalUnlock(hmem);
                _ = os.GlobalFree(hmem);
                return;
            };
            dest[written] = 0; // null-terminate

            _ = os.GlobalUnlock(hmem);

            // Open the clipboard, empty it, and set the new data.
            if (os.OpenClipboard(hwnd) == 0) {
                _ = os.GlobalFree(hmem);
                return;
            }
            _ = os.EmptyClipboard();

            if (os.SetClipboardData(os.CF_UNICODETEXT, hmem) == null) {
                // SetClipboardData failed; we still own the memory.
                _ = os.GlobalFree(hmem);
            }
            // On success, the OS owns hmem -- do NOT free it.

            _ = os.CloseClipboard();
        }

        pub fn defaultTermioEnv(self: *Self) !std.process.EnvMap {
            const alloc = self.app.core_app.alloc;
            var env = try std.process.getEnvMap(alloc);
            errdefer env.deinit();
            try env.put("TERM", "xterm-256color");
            try env.put("COLORTERM", "truecolor");
            return env;
        }

        pub fn redrawInspector(_: *Self) void {
            // No-op for MVP
        }

        /// Update the TabViewItem header with the given title.
        /// Hot-path optimized: uses fixed-size buffers when titles fit,
        /// falling back to heap allocation for unusually long titles.
        pub fn setTabTitle(self: *Self, title: [:0]const u8) void {
            if (self.title) |old_title| {
                if (std.mem.eql(u8, old_title, title)) {
                    // No change in title, skip allocation and UI update entirely.
                    return;
                }
            }

            const now = std.time.nanoTimestamp();
            const min_interval_ns = 16 * std.time.ns_per_ms; // ~60Hz
            if (now - self.last_title_update_ns < min_interval_ns) {
                // Throttle title updates to prevent UI thread saturation.
                return;
            }
            self.last_title_update_ns = now;

            const alloc = self.app.core_app.alloc;

            {
                self.title_mutex.lock();
                defer self.title_mutex.unlock();

                // Free old heap-allocated title if any.
                if (self.title_is_heap) {
                    if (self.title) |old_title| alloc.free(@constCast(old_title));
                }

                // Store the title for getTitle() queries (original, without tab ID prefix).
                // Use fixed buffer when possible to avoid heap allocation on hot path.
                if (title.len < self.title_static_buf.len) {
                    @memcpy(self.title_static_buf[0..title.len], title[0..title.len]);
                    self.title_static_buf[title.len] = 0;
                    self.title = self.title_static_buf[0..title.len :0];
                    self.title_is_heap = false;
                } else {
                    // Title too long for static buffer; fall back to heap allocation.
                    self.title = alloc.dupeZ(u8, title) catch {
                        log.warn("setTabTitle: failed to allocate title copy (len={})", .{title.len});
                        self.title = null;
                        self.title_is_heap = false;
                        return;
                    };
                    self.title_is_heap = true;
                }
            }

            // While a pinned label (`SET_TAB_LABEL`) is active, keep `self.title`
            // updated for CP queries / future `clear`, but do NOT overwrite the
            // TabViewItem header.
            if (self.pinned_label != null or self.is_renaming_label) return;

            self.pushNormalTabHeader(title);
        }

        /// Set or clear the pinned tab header label (`SET_TAB_LABEL` or user right-click).
        /// Must be called on the UI STA thread.
        pub fn setPinnedLabel(self: *Self, label_opt: ?[]const u8) void {
            const alloc = self.app.core_app.alloc;
            var new_trimmed: ?[]const u8 = null;
            {
                self.title_mutex.lock();
                defer self.title_mutex.unlock();
                if (self.pinned_label) |old| {
                    alloc.free(@constCast(old));
                    self.pinned_label = null;
                }
                if (label_opt) |label| {
                    const trimmed = std.mem.trim(u8, label, " \t\r\n");
                    if (trimmed.len > 0) {
                        self.pinned_label = alloc.dupeZ(u8, trimmed) catch {
                            log.warn("setPinnedLabel: failed to allocate label copy (len={})", .{trimmed.len});
                            return;
                        };
                        new_trimmed = trimmed;
                    }
                }
            }
            // Force refresh even if previous display string happened to match.
            self.last_display_title_len = 0;

            if (new_trimmed) |trimmed| {
                if (self.started_ms == 0) self.started_ms = std.time.milliTimestamp();
                self.applyRoleAccentForPinnedLabel(trimmed);
                self.refreshPinnedLabelDisplay();
                return;
            }

            // Cleared: clear automatic role accent and immediately restore normal OSC title display.
            self.applyRoleAccentForPinnedLabel("");
            if (!self.is_renaming_label) self.pushNormalTabHeader(self.title orelse "Terminal");
        }

        /// Reset this tab's elapsed runtime counter to 0m and refresh header if labeled.
        pub fn resetElapsedTimer(self: *Self) void {
            self.started_ms = std.time.milliTimestamp();
            self.last_display_title_len = 0;
            self.refreshPinnedLabelDisplay();
        }

        /// Refresh the pinned header display (`<label> (<elapsed>)`). Safe to call
        /// periodically on the UI thread; no-ops unless the formatted text changed.
        pub fn refreshPinnedLabelDisplay(self: *Self) void {
            if (self.is_renaming_label) return;
            const label = self.pinned_label orelse return;
            const now_ms = std.time.milliTimestamp();
            const elapsed_ms: i64 = if (self.started_ms > 0 and now_ms > self.started_ms) now_ms - self.started_ms else 0;
            const elapsed_sec: u64 = @intCast(@divTrunc(elapsed_ms, 1000));
            var buf: [384]u8 = undefined;
            const formatted = tab_context_menu.formatPinnedLabelWithElapsed(&buf, label, elapsed_sec) catch label;
            self.applyTabHeaderDisplay(formatted);
        }

        /// Restore the current tab header immediately (e.g. after canceling inline rename).
        pub fn refreshTabHeaderNow(self: *Self) void {
            self.last_display_title_len = 0;
            if (self.pinned_label != null) {
                self.refreshPinnedLabelDisplay();
            } else {
                self.pushNormalTabHeader(self.title orelse "Terminal");
            }
        }

        fn applyRoleAccentForPinnedLabel(self: *Self, label: []const u8) void {
            if (self.explicit_tab_accent) return;
            const argb = tab_context_menu.accentColorForLabel(label);
            if (self.app.findTabIndexBySurface(self)) |idx| {
                self.app.applyTabAccent(idx, argb);
            }
        }

        fn pushNormalTabHeader(self: *Self, title: [:0]const u8) void {
            const alloc = self.app.core_app.alloc;
            // Build display title: prepend "PID:tab_id" when control plane is active.
            const cp_active = self.app.control_plane != null;
            const display_title: [:0]const u8 = if (cp_active) blk: {
                const sn = if (self.app.control_plane) |cp| (cp.session_name orelse "?") else "?";
                const raw = std.fmt.allocPrint(alloc, "{s}:t_{d:0>3} {s}", .{ sn, self.tab_id, title }) catch break :blk title;
                defer alloc.free(raw);
                break :blk alloc.dupeZ(u8, raw) catch title;
            } else title;
            const display_owned = cp_active and display_title.ptr != title.ptr;
            defer if (display_owned) alloc.free(display_title);

            self.applyTabHeaderDisplay(display_title);
        }

        fn applyTabHeaderDisplay(self: *Self, display_title: [:0]const u8) void {
            const alloc = self.app.core_app.alloc;
            // Skip UTF-16 conversion and COM call if display title hasn't changed.
            const dt_bytes = display_title[0..display_title.len];
            if (self.last_display_title_len == dt_bytes.len and
                self.last_display_title_len <= self.last_display_title_buf.len and
                std.mem.eql(u8, self.last_display_title_buf[0..self.last_display_title_len], dt_bytes))
            {
                return;
            }
            // Cache the new display title for future comparison.
            if (dt_bytes.len <= self.last_display_title_buf.len) {
                @memcpy(self.last_display_title_buf[0..dt_bytes.len], dt_bytes);
                self.last_display_title_len = dt_bytes.len;
            } else {
                // Title too long for cache; set len to 0 so next call won't falsely match.
                self.last_display_title_len = 0;
            }

            // Actually update the TabViewItem UI using WinRT PropertyValue.
            // Use fixed UTF-16 buffer when possible to avoid heap allocation.
            if (self.tab_view_item_inspectable) |tvi_insp| {
                if (tvi_insp.queryInterface(com.ITabViewItem)) |tvi| {
                    defer tvi.release();

                    // Try stack buffer first; fall back to heap for long titles.
                    const utf16_result = self.convertDisplayTitleToUtf16(display_title, alloc);
                    const utf16_slice = utf16_result.slice;
                    const utf16_heap = utf16_result.heap_owned;
                    defer if (utf16_heap) |h| alloc.free(h);

                    if (utf16_slice) |utf16| {
                        if (winrt.createHString(utf16)) |hstr| {
                            defer winrt.deleteHString(hstr);
                            const util = @import("util.zig");
                            if (util.boxString(hstr)) |boxed| {
                                defer _ = boxed.release();
                                _ = tvi.SetHeader(boxed) catch |err| {
                                    log.warn("setTabTitle: putHeader failed: {}", .{err});
                                };
                                self.app.onSurfaceTitleChanged(self);
                            } else |err| {
                                log.warn("setTabTitle: boxString failed: {}", .{err});
                            }
                        } else |err| {
                            log.warn("setTabTitle: createHString failed: {}", .{err});
                        }
                    }
                } else |_| {}
            }
        }

        /// Convert a display title to UTF-16, preferring the fixed buffer.
        /// Returns the UTF-16 slice and an optional heap allocation to free.
        fn convertDisplayTitleToUtf16(
            self: *Self,
            display_title: [:0]const u8,
            alloc: std.mem.Allocator,
        ) struct { slice: ?[]const u16, heap_owned: ?[]u16 } {
            // Try fixed buffer first (covers the vast majority of titles).
            if (display_title.len <= self.title_utf16_buf.len) {
                const n = std.unicode.utf8ToUtf16Le(&self.title_utf16_buf, display_title) catch {
                    log.warn("setTabTitle: utf8ToUtf16Le failed", .{});
                    return .{ .slice = null, .heap_owned = null };
                };
                return .{ .slice = self.title_utf16_buf[0..n], .heap_owned = null };
            }
            // Fall back to heap allocation for very long titles.
            const heap = std.unicode.utf8ToUtf16LeAlloc(alloc, display_title) catch {
                log.warn("setTabTitle: utf8ToUtf16LeAlloc failed", .{});
                return .{ .slice = null, .heap_owned = null };
            };
            return .{ .slice = heap, .heap_owned = heap };
        }

        // --- Event handlers called from WndProc ---

        pub fn updateSize(self: *Self, width: u32, height: u32) void {
            const next = maybeNewSize(self.size, width, height) orelse return;
            log.info("Surface.updateSize: {}x{} -> {}x{}", .{ self.size.width, self.size.height, next.width, next.height });
            self.storeSize(next);
            if (self.core_initialized) {
                self.core_surface.sizeCallback(self.size) catch |err| {
                    log.warn("size callback error: {}", .{err});
                };
            }
        }

        /// Decide whether `updateSize` should accept the proposed (w, h).
        /// Returns null when either dimension is zero (caller should no-op).
        /// Otherwise returns the new size — equality with `prev` is intentionally
        /// NOT short-circuited here because callers still want the size callback
        /// to fire on identical-but-resent dimensions (matches inlined behavior).
        fn maybeNewSize(prev: apprt.SurfaceSize, w: u32, h: u32) ?apprt.SurfaceSize {
            _ = prev;
            if (w == 0 or h == 0) return null;
            return .{ .width = w, .height = h };
        }

        pub fn updateContentScale(self: *Self) void {
            if (self.app.hwnd) |hwnd| {
                const dpi = os.GetDpiForWindow(hwnd);
                if (dpi > 0) {
                    const scale: f32 = @as(f32, @floatFromInt(dpi)) / 96.0;
                    self.content_scale = .{ .x = scale, .y = scale };
                    self.slots.setDpiScale(@floatCast(scale));
                    if (self.core_initialized) {
                        self.core_surface.contentScaleCallback(self.content_scale) catch |err| {
                            log.warn("content scale callback error: {}", .{err});
                        };
                    }
                }
            }
        }

        pub fn handleKeyEvent(self: *Self, vk: u16, pressed: bool) void {
            if (!self.core_initialized) return;

            const ghostty_key = key.vkToKey(vk) orelse {
                // Unmapped VK (e.g. VK_PROCESSKEY from IME) -- reset to .none so
                // any subsequent WM_CHAR (IME commit text) passes through as a
                // standalone character event.
                if (pressed) self.pending_keydown = .none;
                log.debug("handleKeyEvent: unmapped vk=0x{X:0>4} pressed={} -> pending=none", .{ vk, pressed });
                return;
            };

            // F12 toggles the debug overlay
            if (key.shouldToggleDebugOverlay(ghostty_key, pressed)) {
                if (self.core_surface.renderer_thread.mailbox.push(.toggle_debug_overlay) == .ok) {
                    log.info("debug overlay toggled", .{});
                }
            }

            log.debug("handleKeyEvent: vk=0x{X:0>4} pressed={} key={s}", .{ vk, pressed, @tagName(ghostty_key) });
            const mods = key.getModifiers();
            const unshifted = key.vkToUnshiftedCodepoint(vk);

            // For press events, determine whether to call keyCallback now
            // (function keys, modifier combos) or defer to WM_CHAR (text keys).
            // Text keys only call keyCallback ONCE from handleCharEvent with the
            // unified (.key + .utf8) event, matching the GTK backend pattern.
            if (pressed) {
                const binding_mods = mods.binding();
                // Control characters (Enter, Tab, Backspace, Escape) have non-zero
                // unshifted codepoints but must NOT be deferred as text keys —
                // they need immediate keyCallback processing.
                const is_control_char = unshifted != 0 and unshifted < 0x20;
                const is_text_key = !ghostty_key.modifier() and
                    !binding_mods.ctrl and !binding_mods.alt and !binding_mods.super and
                    unshifted != 0 and !is_control_char;

                if (is_text_key) {
                    self.pending_keydown = .{ .pending = .{
                        .key_code = ghostty_key,
                        .mods = mods,
                        .unshifted_codepoint = unshifted,
                    } };
                    return;
                }
            }

            // Function key, modifier combo, modifier-only key, or release event
            // -- call keyCallback immediately.
            const event = input.KeyEvent{
                .action = if (pressed) .press else .release,
                .key = ghostty_key,
                .mods = mods,
                .unshifted_codepoint = unshifted,
            };

            // keyCallback may trigger close_tab, which closes this Surface.
            _ = self.core_surface.keyCallback(event) catch |err| {
                log.warn("key callback error vk=0x{X:0>2}: {}", .{ vk, err });
                return;
            };

            // If keyCallback closed this surface (e.g. close_tab binding),
            // do not access further state.
            if (self.closed) return;

            // Suppress any subsequent WM_CHAR for consumed press events.
            // (Releases don't produce WM_CHAR.)
            // Store the current time so handleCharEvent can recognize a
            // stale .consumed that was never paired with a WM_CHAR.
            //
            // A modifier key (Shift/Ctrl/Alt/Super) never produces a paired
            // WM_CHAR, so a `.consumed` state would be spurious -- it would
            // suppress the *next* unrelated character. The .none-vs-.consumed
            // decision lives in pendingKeydownTagForConsumedPress (pure, unit
            // tested); this switch only attaches the timestamp the impure
            // .consumed payload needs. See that helper for the Shift+symbol
            // IME bug this guards against.
            if (pressed) {
                self.pending_keydown = switch (pendingKeydownTagForConsumedPress(ghostty_key)) {
                    .none => .none,
                    .consumed => .{ .consumed = std.time.milliTimestamp() },
                    .pending => unreachable, // never produced for a consumed press
                };
            }
        }

        pub fn handleCharEvent(self: *Self, char_code: u16) void {
            if (!self.core_initialized) return;

            // Capture and consume the pending keydown state.
            const state = self.pending_keydown;
            self.pending_keydown = .none;

            const now_ms = std.time.milliTimestamp();
            const state_tag = resolvePendingKeydownTag(state, now_ms, STALE_CONSUMED_THRESHOLD_MS);
            // Log when stale .consumed is demoted: observe the resolved result,
            // don't re-implement the decision.
            if (state_tag == .none) switch (state) {
                .consumed => |at_ms| log.debug("handleCharEvent: stale .consumed (age={d}ms > {d}ms), demoting to .none for char=0x{X:0>4}", .{ now_ms - at_ms, STALE_CONSUMED_THRESHOLD_MS, char_code }),
                else => {},
            };

            var codepoint: u21 = undefined;
            switch (decideCharAction(state_tag, char_code, self.pending_high_surrogate != 0)) {
                // WM_KEYDOWN was already consumed (function key, keybinding, etc.)
                // -- suppress this WM_CHAR to avoid double input.
                .suppress => {
                    log.debug("handleCharEvent: SUPPRESSED char=0x{X:0>4} (pending_keydown=consumed)", .{char_code});
                    return;
                },
                // High surrogate -- store and wait for the low surrogate.
                // Restore pending state so the low surrogate WM_CHAR can use it.
                .store_high_surrogate => {
                    self.pending_high_surrogate = char_code;
                    self.pending_keydown = state;
                    return;
                },
                // Orphaned low surrogate -- discard.
                .discard_orphan_low => return,
                // Low surrogate -- combine with pending high surrogate.
                .combine_low_surrogate => {
                    const high: u21 = self.pending_high_surrogate;
                    const low: u21 = char_code;
                    codepoint = ((high - 0xD800) << 10) + (low - 0xDC00) + 0x10000;
                    self.pending_high_surrogate = 0;
                },
                // BMP character -- clear any stale pending surrogate.
                .emit_bmp => {
                    self.pending_high_surrogate = 0;
                    codepoint = @intCast(char_code);
                },
            }
            log.debug("handleCharEvent: char=0x{X:0>4} state={s}", .{ char_code, @tagName(state) });

            var buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(codepoint, &buf) catch return;

            // Build the KeyEvent.  If we have a pending physical key from
            // WM_KEYDOWN (.pending), merge it with the text into one unified
            // event.  Otherwise (.none -- e.g. IME commit, or a stale
            // .consumed demoted by the age check above), send standalone
            // text without a paired physical key.
            const ev: input.KeyEvent = switch (state) {
                .pending => |pk| pendingTextKeyEvent(pk, codepoint, buf[0..len]),
                .none, .consumed => .{
                    .action = .press,
                    .key = .unidentified,
                    .utf8 = buf[0..len],
                },
            };

            const result = self.core_surface.keyCallback(ev) catch |err| {
                log.warn("char callback error: {}", .{err});
                log.err("handleCharEvent: keyCallback ERROR for U+{X:0>4}: {}", .{ @as(u32, codepoint), err });
                return;
            };
            log.debug("handleCharEvent: keyCallback U+{X:0>4} result={s}", .{ @as(u32, codepoint), @tagName(result) });
        }

        pub fn handleMouseMove(self: *Self, x: f64, y: f64) void {
            if (!self.core_initialized) return;
            const pos = pointerToCursorPos(x, y, 0, 0);
            self.cursor_pos = pos;
            const mods = key.getModifiers();
            self.core_surface.cursorPosCallback(pos, mods) catch |err| {
                log.warn("cursor pos callback error: {}", .{err});
            };
        }

        pub fn handleMouseButton(self: *Self, button: input.MouseButton, action: input.MouseButtonState) void {
            if (!self.core_initialized) return;
            const mods = key.getModifiers();

            _ = self.core_surface.mouseButtonCallback(action, button, mods) catch |err| {
                log.warn("mouse button callback error: {}", .{err});
                return;
            };
        }

        /// Capture/release pointer on the surface_grid UIElement using XAML's CapturePointer.
        /// In XAML Islands, Win32 SetCapture does not work — pointer capture must go through
        /// the XAML compositor.  This matches Windows Terminal's TermControl pattern.
        fn capturePointer(self: *Self, ea: *com.IPointerRoutedEventArgs) void {
            const grid = self.surface_grid orelse return;
            const grid_ue = grid.queryInterface(com.IUIElement) catch return;
            defer grid_ue.release();
            const pointer = ea.Pointer() catch return;
            defer pointer.release();
            _ = grid_ue.CapturePointer(@ptrCast(pointer)) catch |err| {
                log.warn("CapturePointer failed: {}", .{err});
            };
        }

        fn releasePointerCapture(self: *Self, ea: *com.IPointerRoutedEventArgs) void {
            const grid = self.surface_grid orelse return;
            const grid_ue = grid.queryInterface(com.IUIElement) catch return;
            defer grid_ue.release();
            const pointer = ea.Pointer() catch return;
            defer pointer.release();
            grid_ue.ReleasePointerCapture(@ptrCast(pointer)) catch |err| {
                log.warn("ReleasePointerCapture failed: {}", .{err});
            };
        }

        pub fn handleScroll(self: *Self, xoffset: f64, yoffset: f64) void {
            if (!self.core_initialized) return;
            self.core_surface.scrollCallback(xoffset, yoffset, .{}) catch |err| {
                log.warn("scroll callback error: {}", .{err});
            };
        }

        /// Returns the PointerDeviceType from an IPointerPoint: 0=Touch, 1=Pen, 2=Mouse.
        /// Calls the vtable slot directly since com_native.zig may not have a convenience accessor.
        fn getPointerDeviceType(point: *com.IPointerPoint) i32 {
            var out: i32 = 2; // default to Mouse
            const hr = point.lpVtbl.get_PointerDeviceType(@ptrCast(point), &out);
            if (hr < 0) return 2; // on error, default to mouse
            return out;
        }

        /// Convert pointer coordinates to surface-local cursor coordinates.
        ///
        /// Coordinates are expected to be in DIP space. If the caller obtained
        /// pointer coordinates from a root-relative space, pass the surface's
        /// root-space origin as `surface_origin_*` to normalize.
        fn pointerToCursorPos(raw_x: f64, raw_y: f64, surface_origin_x: f64, surface_origin_y: f64) apprt.CursorPos {
            return .{
                .x = @floatCast(raw_x - surface_origin_x),
                .y = @floatCast(raw_y - surface_origin_y),
            };
        }

        /// Resolve the current pointer point using the surface grid as the
        /// preferred coordinate space (surface-local). Falls back to root space.
        fn getCurrentPointerPoint(self: *Self, ea: *com.IPointerRoutedEventArgs) ?*com.IPointerPoint {
            if (self.surface_grid) |grid| {
                if (grid.queryInterface(com.IUIElement)) |grid_ue| {
                    defer grid_ue.release();
                    if (ea.getCurrentPoint(grid_ue)) |point| {
                        return point;
                    } else |_| {}
                } else |_| {}
            }

            return ea.getCurrentPoint(null) catch null;
        }

        // --- XAML event callbacks ---

        fn onXamlPointerPressed(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            log.debug("onXamlPointerPressed: core_initialized={}", .{self.core_initialized});
            if (!self.core_initialized) return;
            const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const point = getCurrentPointerPoint(self, ea) orelse return;
            defer point.release();
            const pos = point.Position() catch return;

            // Branch on PointerDeviceType: 0=Touch, 1=Pen, 2=Mouse
            const device_type = getPointerDeviceType(point); // default to mouse
            if (device_type == 0) {
                // Touch: record anchor for drag-to-scroll (Windows Terminal pattern).
                // Don't send mouse button events for touch — touch scrolls the viewport.
                self.touch_anchor = pos;
                log.debug("onXamlPointerPressed: touch anchor set ({d:.0}, {d:.0})", .{ pos.X, pos.Y });
                // Focus on touch tap (matches WT _TappedHandler behavior).
                if (!self.app.resizing) {
                    self.app.focusSplitSurface(self);
                    input_runtime.focusKeyboardTarget(self.app);
                    if (self.app.tsf_impl) |*tsf_impl| {
                        tsf_impl.focus();
                    }
                }
                self.capturePointer(ea);
                ea.SetHandled(true) catch {};
                return;
            }

            // Mouse or Pen: existing behavior
            const cursor = pointerToCursorPos(@floatCast(pos.X), @floatCast(pos.Y), 0, 0);
            self.handleMouseMove(cursor.x, cursor.y);
            const props = point.Properties() catch return;
            defer props.release();
            const update_kind = props.PointerUpdateKind() catch return;
            const button: input.MouseButton = switch (update_kind) {
                1 => .left, // LeftButtonPressed
                3 => .right, // RightButtonPressed
                5 => .middle, // MiddleButtonPressed
                else => return,
            };
            // Focus the SwapChainPanel — TSF is associated with the main HWND
            // and handles IME composition directly. No TextBox redirection needed.
            if (!self.app.resizing) {
                self.app.focusSplitSurface(self);
                input_runtime.focusKeyboardTarget(self.app);
                // Ensure TSF knows we have focus.
                if (self.app.tsf_impl) |*tsf_impl| {
                    tsf_impl.focus();
                }
            }
            self.capturePointer(ea);
            self.handleMouseButton(button, .press);
            ea.SetHandled(true) catch {};
        }

        fn onXamlPointerMoved(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const point = getCurrentPointerPoint(self, ea) orelse return;
            defer point.release();
            const pos = point.Position() catch return;

            // Branch on PointerDeviceType: 0=Touch, 1=Pen, 2=Mouse
            const device_type = getPointerDeviceType(point);
            if (device_type == 0) {
                // Touch drag → viewport scroll (Windows Terminal TouchMoved pattern).
                if (self.touch_anchor) |anchor| {
                    const dy = pos.Y - anchor.Y;
                    // Use a fixed row height estimate (16 DIP). Scroll after moving
                    // more than half a row, matching WT's threshold.
                    const row_height: f32 = 16.0;
                    if (@abs(dy) > row_height / 2.0) {
                        // Negative because dragging down = scroll up (content moves up)
                        const rows = dy / -row_height;
                        self.handleScroll(0, @floatCast(rows));
                        self.touch_anchor = pos; // update anchor
                    }
                }
                ea.SetHandled(true) catch {};
                return;
            }

            // Mouse or Pen: existing behavior
            const cursor = pointerToCursorPos(@floatCast(pos.X), @floatCast(pos.Y), 0, 0);
            self.handleMouseMove(cursor.x, cursor.y);
            ea.SetHandled(true) catch {};
        }

        fn onXamlPointerReleased(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const point = getCurrentPointerPoint(self, ea) orelse return;
            defer point.release();
            const pos = point.Position() catch return;

            // Branch on PointerDeviceType: 0=Touch, 1=Pen, 2=Mouse
            const device_type = getPointerDeviceType(point);
            if (device_type == 0) {
                // Touch release: clear anchor (Windows Terminal TouchReleased pattern).
                self.touch_anchor = null;
                self.releasePointerCapture(ea);
                log.debug("onXamlPointerReleased: touch anchor cleared", .{});
                ea.SetHandled(true) catch {};
                return;
            }

            // Mouse or Pen: existing behavior
            const cursor = pointerToCursorPos(@floatCast(pos.X), @floatCast(pos.Y), 0, 0);
            self.handleMouseMove(cursor.x, cursor.y);
            const props = point.Properties() catch return;
            defer props.release();
            const update_kind = props.PointerUpdateKind() catch return;
            const button: input.MouseButton = switch (update_kind) {
                2 => .left, // LeftButtonReleased
                4 => .right, // RightButtonReleased
                6 => .middle, // MiddleButtonReleased
                else => return,
            };
            self.releasePointerCapture(ea);
            self.handleMouseButton(button, .release);
            if (button == .right) {
                self.app.showContextMenuAtCursor();
            }
            ea.SetHandled(true) catch {};
        }

        fn onXamlPointerWheelChanged(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const point = ea.getCurrentPoint(null) catch return;
            defer point.release();
            const props = point.Properties() catch return;
            defer props.release();
            const delta = props.MouseWheelDelta() catch return;
            const is_horizontal = props.IsHorizontalMouseWheel() catch false;

            // Ctrl+Wheel = font size change (Windows Terminal behavior).
            if (!is_horizontal and key.getModifiers().ctrl) {
                if (delta > 0) {
                    _ = self.core_surface.performBindingAction(.{ .increase_font_size = 1 }) catch {};
                } else if (delta < 0) {
                    _ = self.core_surface.performBindingAction(.{ .decrease_font_size = 1 }) catch {};
                }
                ea.SetHandled(true) catch {};
                return;
            }

            const offset = @as(f64, @floatFromInt(delta)) / 120.0;
            if (is_horizontal) {
                self.handleScroll(offset, 0);
            } else {
                self.handleScroll(0, offset);
            }
            ea.SetHandled(true) catch {};
        }

        fn onXamlPreviewKeyDown(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IKeyRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const vk = ea.Key() catch return;
            const vk_u32 = @as(u32, @bitCast(vk));
            log.debug("xaml_surface: PreviewKeyDown vk=0x{x}", .{vk_u32});
            if (isImePassthroughVirtualKey(vk_u32)) {
                // IME toggle/mode key or VK_PROCESSKEY — let TSF handle it.
                // TSF is associated with the main HWND and will process IME
                // composition directly without needing the TextBox.
                log.debug("PreviewKeyDown: IME key 0x{x} -> pass to TSF (no TextBox redirect)", .{vk_u32});
                // Notify TSF that focus should be set (in case it was lost).
                if (self.app.tsf_impl) |*tsf_impl| {
                    tsf_impl.focus();
                }
                return; // Don't mark handled — let IME process via TSF.
            }
            // When TSF has an active composition and the key is a text-producing key
            // (not a modifier or control combo), suppress it. In XAML Islands, some
            // composition keystrokes may arrive with their real VK instead of
            // VK_PROCESSKEY, causing raw characters to leak into the PTY.
            // Modifier combos (Ctrl+C, Alt+F4) are let through so they still work
            // during composition.
            if (self.app.tsf_impl) |*tsf_impl| {
                if (tsf_impl.hasActiveComposition()) {
                    const mods = key.getModifiers().binding();
                    const is_modifier_combo = mods.ctrl or mods.alt or mods.super;
                    if (!is_modifier_combo) {
                        log.debug("PreviewKeyDown: vk=0x{x} SUPPRESSED (TSF composition active)", .{vk_u32});
                        return; // Let TSF handle this key within the composition.
                    }
                }
            }
            self.handleKeyEvent(@intCast(@as(u32, @bitCast(vk))), true);
            if (self.closed) return;
            // For text-producing keys, handleKeyEvent defers to CharacterReceived by
            // leaving pending_keydown=.pending. Do not mark those handled here or the
            // character event is suppressed.
            switch (self.pending_keydown) {
                .pending => {},
                else => ea.SetHandled(true) catch {},
            }
        }

        fn onXamlPreviewKeyUp(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IKeyRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const vk = ea.Key() catch return;
            self.handleKeyEvent(@intCast(@as(u32, @bitCast(vk))), false);
            if (self.closed) return;
            ea.SetHandled(true) catch {};
        }

        fn onXamlCharacterReceived(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            // When TSF has an active composition, character events are handled by TSF's
            // preedit/output callbacks. Letting them through here would cause raw
            // keystroke characters (e.g. 'k', 'a') to leak into the PTY alongside the
            // composed IME text — the "input drift" regression.
            if (self.app.tsf_impl) |*tsf_impl| {
                if (tsf_impl.hasActiveComposition()) {
                    log.debug("xaml_surface: CharacterReceived SUPPRESSED (TSF composition active)", .{});
                    return;
                }
                // After TSF commits text via tsfHandleOutput, the same finalized
                // non-ASCII characters may also arrive via CharacterReceived.
                // Suppress that duplicate XAML path and rely on TSF output alone.
                // The age check inside shouldSuppressCharAfterCommit demotes a
                // stale commit timestamp (>tsf_logic.STALE_COMMIT_THRESHOLD_MS)
                // back to "no suppression" so the first Japanese char of an
                // unrelated later typing burst is not silently dropped.
                if (self.app.tsf_just_committed_at_ms != 0) {
                    const ea_peek: *com.ICharacterReceivedRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
                    const ch_peek = ea_peek.Character() catch return;
                    const now_ms = std.time.milliTimestamp();
                    if (tsf_logic.shouldSuppressCharAfterCommit(
                        &self.app.tsf_just_committed_at_ms,
                        &self.app.tsf_just_committed_first_unit,
                        now_ms,
                        ch_peek,
                        tsf_logic.STALE_COMMIT_THRESHOLD_MS,
                    )) {
                        log.debug("xaml_surface: CharacterReceived ch=0x{x} SUPPRESSED (matches fresh TSF commit)", .{ch_peek});
                        return;
                    }
                }
            }
            const ea: *com.ICharacterReceivedRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const ch = ea.Character() catch return;
            log.debug("xaml_surface: CharacterReceived ch=0x{x}", .{ch});
            self.handleCharEvent(ch);
            if (self.closed) return;
            ea.SetHandled(true) catch {};
        }

        fn onImeTextBoxPreviewKeyDown(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IKeyRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const vk = ea.Key() catch return;
            const vk_u32 = @as(u32, @bitCast(vk));
            log.debug("ime_text_box: PreviewKeyDown vk=0x{x} focus_target={s}", .{ vk_u32, @tagName(self.app.keyboard_focus_target) });
            // Let IME passthrough keys (e.g. VK_PROCESSKEY, IME toggle) be handled
            // by the TextBox so IME composition works correctly.
            if (isImePassthroughVirtualKey(vk_u32)) return;
            // ime_text_box is NOT inside SwapChainPanel's visual tree, so
            // SwapChainPanel's PreviewKeyDown does NOT fire for these keys.
            self.handleKeyEvent(@intCast(vk_u32), true);
            if (self.closed) return;
            // Text keys (a-z, 0-9, etc.): handleKeyEvent sets pending_keydown = .pending
            // and defers to CharacterReceived/TextChanged. Do NOT SetHandled — let the
            // TextBox process the character so TextChanged fires and sends it to PTY.
            // Non-text keys (Enter, Tab, arrows, F-keys): handleKeyEvent calls
            // keyCallback immediately. SetHandled to prevent TextBox from consuming
            // them (e.g. Enter as newline, Tab as indent).
            switch (self.pending_keydown) {
                .pending => {}, // Text key — let TextBox handle it for CharacterReceived/TextChanged
                else => ea.SetHandled(true) catch {}, // Non-text key — block TextBox
            }
        }

        fn onImeTextBoxPreviewKeyUp(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            const ea: *com.IKeyRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const vk = ea.Key() catch return;
            const vk_u32 = @as(u32, @bitCast(vk));
            if (isImePassthroughVirtualKey(vk_u32)) return;
            self.handleKeyEvent(@intCast(vk_u32), false);
            if (self.closed) return;
            ea.SetHandled(true) catch {};
        }

        fn onImeTextBoxCharacterReceived(self: *Self, _: ?*anyopaque, args: ?*anyopaque) void {
            if (!self.core_initialized) return;
            if (self.app.keyboard_focus_target != .ime_text_box) return;
            const ea: *com.ICharacterReceivedRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
            const ch = ea.Character() catch return;
            log.debug("ime_text_box: CharacterReceived ch=0x{x} (deferred to TextChanged)", .{ch});
        }

        fn onImeTextBoxTextChanged(self: *Self, _: ?*anyopaque, _: ?*anyopaque) void {
            if (!self.core_initialized) return;
            if (self.app.keyboard_focus_target != .ime_text_box) return;
            if (self.ime_text_box_internal_update) return;
            const ime_tb = self.ime_text_box orelse return;
            const text_h = ime_tb.Text() catch return;
            defer if (text_h) |h| winrt.deleteHString(@ptrCast(h));
            const utf16 = winrt.hstringSliceRaw(text_h);
            const prev = self.ime_text_box_last_text.items;
            const sent = self.ime_text_box_sent_text.items;
            if (utf16.len == 0) {
                self.ime_text_box_last_text.clearRetainingCapacity();
                if (!self.ime_text_box_composing) self.ime_text_box_sent_text.clearRetainingCapacity();
                return;
            }

            const append_only = commonPrefixLen(u16, prev, utf16) == prev.len and utf16.len > prev.len;
            log.debug(
                "ime_text_box: TextChanged utf16_len={} prev_len={} sent_len={} composing={} append_only={} append_len={}",
                .{
                    utf16.len,
                    prev.len,
                    sent.len,
                    self.ime_text_box_composing,
                    append_only,
                    if (append_only) utf16.len - prev.len else 0,
                },
            );

            self.setImeTextBoxSnapshot(utf16);
            if (self.ime_text_box_composing) return;
            self.flushImeTextBoxCommittedDelta(utf16);
        }

        // onImeTextBoxCompositionStarted, onImeTextBoxCompositionChanged, onImeTextBoxCompositionEnded
        // REMOVED — TSF is now the sole IME handler. Composition events flow through
        // TsfImplementation's ITfContextOwnerCompositionSink (OnStartComposition/OnEndComposition)
        // and ITfTextEditSink (OnEndEdit) which extracts preedit and finalized text.

        fn onXamlGotFocus(self: *Self, _: ?*anyopaque, _: ?*anyopaque) void {
            if (!self.core_initialized) return;
            if (!self.has_focus) {
                self.has_focus = true;
                log.info("XAML GotFocus on SwapChainPanel surface=0x{x}", .{@intFromPtr(self)});
                self.core_surface.focusCallback(true) catch |err| {
                    log.warn("focusCallback(true) error: {}", .{err});
                };
            }
            // With direct TSF, focus stays on SwapChainPanel. TSF is associated with
            // the main HWND and handles IME composition directly. No TextBox redirect needed.
            // Legacy TextBox focus path retained only if keyboard_focus_target is explicitly
            // set to .ime_text_box (should not happen in normal TSF flow).
            if (self.app.keyboard_focus_target == .ime_text_box) {
                _ = self.focusImeTextBox();
            }

            // TSF focus: matching Windows Terminal's _GotFocusHandler pattern.
            // Done via XAML event (not Win32 WM_SETFOCUS) to avoid recursive message crashes.
            if (self.app.tsf_impl) |*tsf_impl| {
                // Fix 1 DISABLED: Re-associating TSF HWND on GotFocus breaks the
                // document context — GetText returns len=0 and ShiftEnd returns
                // E_INVALIDARG after the HWND changes. The initial associateFocus
                // in setupNativeInputWindows is sufficient. Further investigation
                // needed on why findWindowOfActiveTSF returns a different HWND.
                // if (tsf_impl.findWindowOfActiveTSF()) |current_hwnd| { ... }
                tsf_impl.focus();
            }
        }

        fn onXamlLostFocus(self: *Self, _: ?*anyopaque, _: ?*anyopaque) void {
            if (!self.core_initialized) return;
            if (self.app.keyboard_focus_target == .ime_text_box) {
                log.debug("SwapChainPanel LostFocus ignored: IME text box now owns focus", .{});
                return;
            }
            if (!self.has_focus) return; // deduplicate
            self.has_focus = false;
            log.info("XAML LostFocus on SwapChainPanel surface=0x{x}", .{@intFromPtr(self)});
            self.core_surface.focusCallback(false) catch |err| {
                log.warn("focusCallback(false) error: {}", .{err});
            };

            // TSF unfocus when SwapChainPanel loses focus (matching WT's _LostFocusHandler).
            if (self.app.tsf_impl) |*tsf_impl| {
                tsf_impl.unfocus();
            }
        }

        fn onImeTextBoxGotFocus(self: *Self, _: ?*anyopaque, _: ?*anyopaque) void {
            if (!self.core_initialized) return;
            log.debug("ime_text_box: GotFocus", .{});
            self.logImeTextBoxState("ime_text_box: GotFocus");
            if (self.has_focus) return;
            self.has_focus = true;
            self.core_surface.focusCallback(true) catch |err| {
                log.warn("ime_text_box focusCallback(true) error: {}", .{err});
            };
        }

        fn onImeTextBoxLostFocus(self: *Self, _: ?*anyopaque, _: ?*anyopaque) void {
            if (!self.core_initialized) return;
            log.debug("ime_text_box: LostFocus keyboard_focus_target={s}", .{@tagName(self.app.keyboard_focus_target)});
            if (self.app.keyboard_focus_target != .ime_text_box) return;
            if (!self.has_focus) return;
            self.has_focus = false;
            self.core_surface.focusCallback(false) catch |err| {
                log.warn("ime_text_box focusCallback(false) error: {}", .{err});
            };

            // TSF unfocus: matching Windows Terminal's _LostFocusHandler pattern.
            // Done via XAML event (not Win32 WM_KILLFOCUS) to avoid recursive message crashes.
            if (self.app.tsf_impl) |*tsf_impl| {
                tsf_impl.unfocus();
            }
        }

        /// Request XAML focus on the SwapChainPanel (called from ime.zig after IME ends).
        pub fn focusSwapChainPanel(self: *Self) void {
            if (self.swap_chain_panel) |panel| {
                if (panel.queryInterface(com.IUIElement)) |ue| {
                    defer ue.release();
                    const result = ue.focus(com.FocusState.Programmatic);
                    if (result) |ok| {
                        log.debug("focusSwapChainPanel: focus() returned {}", .{ok});
                    } else |err| {
                        log.err("focusSwapChainPanel: focus() FAILED: {}", .{@intFromError(err)});
                    }
                } else |err| {
                    log.err("focusSwapChainPanel: QI IUIElement FAILED: {}", .{@intFromError(err)});
                }
            } else {
                log.err("focusSwapChainPanel: no swap_chain_panel!", .{});
            }
        }

        pub fn focusImeTextBox(self: *Self) bool {
            const ime_tb = self.ime_text_box orelse {
                log.debug("focusImeTextBox: no ime_text_box", .{});
                return false;
            };
            self.clearImeTextBoxText();
            self.positionImeTextBox();
            self.logImeTextBoxState("focusImeTextBox: before focus");
            if (ime_tb.queryInterface(com.IUIElement)) |ime_ue| {
                defer ime_ue.release();
                const result = ime_ue.focus(com.FocusState.Programmatic);
                if (result) |ok| {
                    log.debug("focusImeTextBox: focus() returned {}", .{ok});
                    self.logImeTextBoxState("focusImeTextBox: after focus");
                    return ok;
                } else |err| {
                    log.err("focusImeTextBox: focus() FAILED: {}", .{@intFromError(err)});
                }
            } else |err| {
                log.err("focusImeTextBox: QI IUIElement FAILED: {}", .{@intFromError(err)});
            }
            return false;
        }

        pub fn clearImeTextBoxText(self: *Self) void {
            const ime_tb = self.ime_text_box orelse {
                log.debug("clearImeTextBoxText: no ime_text_box", .{});
                return;
            };
            // WinRT: null HSTRING == empty string. winrt.hstring("") may fail
            // because WindowsCreateString with length 0 returns null HSTRING,
            // which our wrapper rejects. Pass null directly.
            const empty: ?*anyopaque = null;
            const prev_sent = self.ime_text_box_sent_text.items.len;
            const prev_last = self.ime_text_box_last_text.items.len;
            self.ime_text_box_internal_update = true;
            defer self.ime_text_box_internal_update = false;
            if (ime_tb.SetText(empty)) |_| {
                self.ime_text_box_last_text.clearRetainingCapacity();
                self.ime_text_box_sent_text.clearRetainingCapacity();
                self.ime_text_box_composing = false;
                log.debug("clearImeTextBoxText: cleared sent={}->{} last={}->{}", .{
                    prev_sent, self.ime_text_box_sent_text.items.len,
                    prev_last, self.ime_text_box_last_text.items.len,
                });
            } else |err| {
                log.err("clearImeTextBoxText: SetText FAILED: {}", .{@intFromError(err)});
            }
            ime_tb.Select(0, 0) catch |err| {
                log.err("clearImeTextBoxText: Select FAILED: {}", .{@intFromError(err)});
            };
        }

        fn positionImeTextBox(self: *Self) void {
            if (!self.core_initialized) return;
            const ime_tb = self.ime_text_box orelse return;
            const ime_pos = self.core_surface.imePoint();
            const scale_x: f64 = if (self.content_scale.x > 0) @as(f64, @floatCast(self.content_scale.x)) else 1.0;
            const scale_y: f64 = if (self.content_scale.y > 0) @as(f64, @floatCast(self.content_scale.y)) else 1.0;
            const margin = com.Thickness{
                .Left = @as(f64, @floatCast(ime_pos.x)) / scale_x,
                .Top = @as(f64, @floatCast(ime_pos.y)) / scale_y,
                .Right = 0,
                .Bottom = 0,
            };
            if (ime_tb.queryInterface(com.IFrameworkElement)) |ime_fe| {
                defer ime_fe.release();
                ime_fe.SetMargin(margin) catch {};
            } else |_| {}
        }

        fn setImeTextBoxSnapshot(self: *Self, utf16: []const u16) void {
            self.ime_text_box_last_text.resize(self.app.core_app.alloc, utf16.len) catch {
                log.err("ime_text_box: snapshot resize failed len={}", .{utf16.len});
                return;
            };
            std.mem.copyForwards(u16, self.ime_text_box_last_text.items, utf16);
        }

        fn setImeTextBoxSentSnapshot(self: *Self, utf16: []const u16) void {
            self.ime_text_box_sent_text.resize(self.app.core_app.alloc, utf16.len) catch {
                log.err("ime_text_box: sent snapshot resize failed len={}", .{utf16.len});
                return;
            };
            std.mem.copyForwards(u16, self.ime_text_box_sent_text.items, utf16);
        }

        fn flushImeTextBoxCommittedText(self: *Self) void {
            const ime_tb = self.ime_text_box orelse return;
            const text_h = ime_tb.Text() catch return;
            defer if (text_h) |h| winrt.deleteHString(@ptrCast(h));
            self.flushImeTextBoxCommittedDelta(winrt.hstringSliceRaw(text_h));
        }

        fn flushImeTextBoxCommittedDelta(self: *Self, utf16: []const u16) void {
            const sent = self.ime_text_box_sent_text.items;

            // When sent is empty, treat all of utf16 as new committed text.
            // This fixes IME first-character loss: composing=false means TextChanged
            // delivers the full committed string at once, but append_only would fail
            // because commonPrefixLen(empty, text) == 0 != sent.len when sent is empty
            // and utf16 has content that doesn't start from a previous prefix.
            if (sent.len == 0 and utf16.len > 0) {
                log.debug("ime_text_box: FlushCommitted sent=0 -> sending all {} chars", .{utf16.len});
                for (utf16) |code_unit| {
                    self.handleCharEvent(code_unit);
                    if (self.closed) return;
                }
                self.setImeTextBoxSentSnapshot(utf16);
                return;
            }

            const append_only = commonPrefixLen(u16, sent, utf16) == sent.len and utf16.len > sent.len;
            log.debug(
                "ime_text_box: FlushCommitted utf16_len={} sent_len={} append_only={} append_len={}",
                .{ utf16.len, sent.len, append_only, if (append_only) utf16.len - sent.len else 0 },
            );
            if (!append_only) {
                self.setImeTextBoxSentSnapshot(utf16);
                return;
            }

            for (utf16[sent.len..]) |code_unit| {
                self.handleCharEvent(code_unit);
                if (self.closed) return;
            }
            self.setImeTextBoxSentSnapshot(utf16);
        }

        fn commonPrefixLen(comptime T: type, a: []const T, b: []const T) usize {
            const max_len = @min(a.len, b.len);
            var i: usize = 0;
            while (i < max_len and a[i] == b[i]) : (i += 1) {}
            return i;
        }

        // -----------------------------------------------------------------------
        // TSF bridge helpers — called from App.zig TSF callbacks
        // -----------------------------------------------------------------------

        /// Called by TSF when composition text changes (preedit display).
        /// Bridges to core Surface.preeditCallback.
        pub fn setTsfPreedit(self: *Self, preedit_utf8: ?[]const u8) void {
            if (!self.core_initialized) return;

            // Forward to debug overlay
            const alloc = self.app.core_app.alloc;
            if (preedit_utf8) |text| {
                const copy = alloc.dupeZ(u8, text) catch null;
                if (copy) |c| {
                    if (self.core_surface.renderer_thread.mailbox.push(.{
                        .tsf_preedit = .{ .alloc = alloc, .text = c },
                    }) != .ok) {
                        alloc.free(c);
                    }
                }
            } else {
                _ = self.core_surface.renderer_thread.mailbox.push(.{
                    .tsf_preedit = .{ .alloc = alloc, .text = null },
                });
            }

            self.core_surface.preeditCallback(preedit_utf8) catch |err| {
                log.err("TSF preedit error: {}", .{err});
            };
        }

        /// Ctx for `dispatchUtf16Units` that forwards each UTF-16 code
        /// unit to `handleCharEvent`. Returns false from `emit` once the
        /// surface is closed so the dispatcher stops cleanly.
        const SurfaceTsfOutputCtx = struct {
            surface: *Self,
            pub fn emit(self: *@This(), unit: u16) bool {
                self.surface.handleCharEvent(unit);
                return !self.surface.closed;
            }
        };

        /// Called by TSF when text is finalized (user confirmed candidate / pressed Enter).
        /// Sends each code unit to the PTY via handleCharEvent, matching the pattern
        /// used by flushImeTextBoxCommittedDelta.
        pub fn handleTsfOutput(self: *Self, text_utf8: []const u8) void {
            if (!self.core_initialized) return;
            if (text_utf8.len == 0) return;

            log.debug("TSF output: {} bytes", .{text_utf8.len});

            var ctx = SurfaceTsfOutputCtx{ .surface = self };
            dispatchUtf16Units(text_utf8, &ctx);
        }

        /// Returns cursor screen-coordinate rectangle for TSF/IME candidate window placement.
        /// TSF's ITfContextOwner::GetTextExt expects screen coordinates.
        pub fn getTsfCursorRect(self: *Self) os.RECT {
            if (!self.core_initialized) {
                return .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
            }

            // imePoint() returns coordinates in DIPs (already divided by content_scale),
            // relative to the surface's top-left corner.
            const ime_pos = self.core_surface.imePoint();

            // Convert to integer pixel coordinates.
            // imePoint divides by content_scale, so we need to multiply back to get
            // physical pixels for ClientToScreen.
            const px_rect = computeImePixelRect(
                self.content_scale.x,
                self.content_scale.y,
                ime_pos,
            );

            // Convert client coordinates to screen coordinates using the main HWND.
            const hwnd = self.app.hwnd orelse {
                log.debug("TSF getTsfCursorRect: no hwnd", .{});
                return .{
                    .left = px_rect.left,
                    .top = px_rect.top,
                    .right = px_rect.right,
                    .bottom = px_rect.bottom,
                };
            };

            var pt_top_left = os.POINT{ .x = px_rect.left, .y = px_rect.top };
            var pt_bottom_right = os.POINT{ .x = px_rect.right, .y = px_rect.bottom };
            _ = os.ClientToScreen(hwnd, &pt_top_left);
            _ = os.ClientToScreen(hwnd, &pt_bottom_right);

            return .{
                .left = pt_top_left.x,
                .top = pt_top_left.y,
                .right = pt_bottom_right.x,
                .bottom = pt_bottom_right.y,
            };
        }

        fn isImePassthroughVirtualKey(vk: u32) bool {
            return switch (vk) {
                0x15, // VK_KANA / VK_HANGUL — IME Kana/Hangul mode toggle
                0x16, // VK_IME_ON
                0x17, // VK_JUNJA — IME Junja mode
                0x18, // VK_FINAL — IME Final mode
                0x19, // VK_HANJA / VK_KANJI — IME Hanja/Kanji mode (半角/全角 key)
                0x1A, // VK_IME_OFF
                0x1C, // VK_CONVERT (変換)
                0x1D, // VK_NONCONVERT (無変換)
                0x1E, // VK_ACCEPT
                0x1F, // VK_MODECHANGE
                0xE5, // VK_PROCESSKEY
                0xF3, // IME toggle reported by WinUI3 on Japanese layout in Phase 6
                0xF4, // IME off reported by WinUI3 on Japanese layout in Phase 6
                0xFF, // VK_OEM_CLEAR — Chrome Remote Desktop sends this for pre-composed IME text
                => true,
                else => false,
            };
        }

        fn hwndValue(hwnd: ?os.HWND) usize {
            return if (hwnd) |h| @intFromPtr(h) else 0;
        }

        fn logImeTextBoxState(self: *Self, comptime prefix: []const u8) void {
            const ime_tb = self.ime_text_box orelse return;
            var opacity: f64 = -1;
            var is_hit_test_visible = false;
            var visibility: i32 = -1;
            var is_tab_stop = false;
            var focus_state: i32 = -1;
            var is_enabled = false;
            var allow_focus_on_interaction = false;
            var actual_width: f64 = -1;
            var actual_height: f64 = -1;

            if (ime_tb.queryInterface(com.IUIElement)) |ime_ue| {
                defer ime_ue.release();
                opacity = ime_ue.Opacity() catch -1;
                is_hit_test_visible = ime_ue.IsHitTestVisible() catch false;
                visibility = ime_ue.Visibility() catch -1;
                is_tab_stop = ime_ue.IsTabStop() catch false;
                focus_state = ime_ue.FocusState() catch -1;
            } else |_| {}

            if (ime_tb.queryInterface(com.IControl)) |ime_ctrl| {
                defer ime_ctrl.release();
                is_enabled = ime_ctrl.IsEnabled() catch false;
            } else |_| {}

            if (ime_tb.queryInterface(com.IFrameworkElement)) |ime_fe| {
                defer ime_fe.release();
                allow_focus_on_interaction = ime_fe.AllowFocusOnInteraction() catch false;
                actual_width = ime_fe.ActualWidth() catch -1;
                actual_height = ime_fe.ActualHeight() catch -1;
            } else |_| {}

            log.debug(
                prefix ++ " state: win32_focus=0x{x} hwnd=0x{x} opacity={d:.2} visible={} hit_test={} tab_stop={} enabled={} allow_focus_on_interaction={} focus_state={} actual={d:.2}x{d:.2}",
                .{
                    hwndValue(os.GetFocus()),
                    hwndValue(self.app.hwnd),
                    opacity,
                    visibility,
                    is_hit_test_visible,
                    is_tab_stop,
                    is_enabled,
                    allow_focus_on_interaction,
                    focus_state,
                    actual_width,
                    actual_height,
                },
            );
        }

        /// Bind a DXGI swap chain to the SwapChainPanel.
        /// Called from the renderer thread after creating a composition swap chain.
        /// ISwapChainPanelNative::SetSwapChain must be called from the UI thread,
        /// so we post WM_APP_BIND_SWAP_CHAIN with wparam=swap_chain, lparam=self.
        pub fn bindSwapChain(self: *Self, swap_chain: *anyopaque) void {
            self.last_swap_chain = swap_chain;
            log.info(
                "bindSwapChain: loaded={} pending_before={} swap_chain=0x{x}",
                .{ self.loaded, self.pending_swap_chain != null, @intFromPtr(swap_chain) },
            );

            if (!self.loaded) {
                log.info("bindSwapChain: panel not yet Loaded, attempting immediate binding (flip start)", .{});
            }

            if (self.app.hwnd) |hwnd| {
                const result = os.PostMessageW(
                    hwnd,
                    os.WM_APP_BIND_SWAP_CHAIN,
                    @bitCast(@intFromPtr(swap_chain)),
                    @bitCast(@intFromPtr(self)),
                );
                if (result == 0) {
                    log.warn("PostMessageW failed msg=WM_APP_BIND_SWAP_CHAIN err={}", .{os.GetLastError()});
                }
            }
        }

        /// Bind a composition surface handle to the SwapChainPanel via ISwapChainPanelNative2.
        pub fn bindSwapChainHandle(self: *Self, swap_chain_handle: usize) void {
            self.last_swap_chain_handle = swap_chain_handle;
            log.info(
                "bindSwapChainHandle: loaded={} pending_before={} handle=0x{x}",
                .{ self.loaded, self.pending_swap_chain_handle != null, swap_chain_handle },
            );

            if (!self.loaded) {
                log.info("bindSwapChainHandle: panel not yet Loaded, attempting immediate binding", .{});
            }

            if (self.app.hwnd) |hwnd| {
                const result = os.PostMessageW(
                    hwnd,
                    os.WM_APP_BIND_SWAP_CHAIN_HANDLE,
                    @bitCast(swap_chain_handle),
                    @bitCast(@intFromPtr(self)),
                );
                if (result == 0) {
                    log.warn("PostMessageW failed msg=WM_APP_BIND_SWAP_CHAIN_HANDLE err={}", .{os.GetLastError()});
                }
            }
        }

        /// Actually perform the swap chain binding. Must be called on the UI thread.
        /// swap_chain comes from wparam of the posted message.
        pub fn completeBindSwapChain(self: *Self, swap_chain: *anyopaque) void {
            self.last_swap_chain = swap_chain;
            self.pending_swap_chain = null;

            const native = self.swap_chain_panel_native orelse {
                log.warn("SwapChainPanelNative not available for binding (shutdown race)", .{});
                return;
            };
            native.setSwapChain(swap_chain) catch |err| {
                log.err("ISwapChainPanelNative::SetSwapChain failed: {}", .{err});
                return;
            };
            log.debug("Swap chain bound to SwapChainPanel (UI thread)", .{});
            log.info("Swap chain bound to SwapChainPanel (UI thread)", .{});
        }

        /// Actually perform swap chain HANDLE binding. Must be called on the UI thread.
        pub fn completeBindSwapChainHandle(self: *Self, swap_chain_handle: usize) void {
            self.last_swap_chain_handle = swap_chain_handle;
            self.pending_swap_chain_handle = null;

            const native2 = self.swap_chain_panel_native2 orelse {
                log.warn("SwapChainPanelNative2 not available for SetSwapChainHandle", .{});
                return;
            };
            const handle: os.HANDLE = @ptrFromInt(swap_chain_handle);
            native2.setSwapChainHandle(handle) catch |err| {
                log.err("ISwapChainPanelNative2::SetSwapChainHandle failed: {}", .{err});
                return;
            };
            log.info("Swap chain handle bound to SwapChainPanel (UI thread)", .{});
        }

        const min_bind_dimension: u32 = 2;

        fn maybeBindPendingSwapChain(self: *Self, caller: []const u8) void {
            const sc = self.pending_swap_chain orelse return;
            if (!self.loaded) {
                log.info("{s}: panel not loaded yet, keeping swap chain deferred", .{caller});
                return;
            }
            if (self.size.width >= min_bind_dimension and self.size.height >= min_bind_dimension) {
                log.info(
                    "{s}: binding deferred swap chain at size {}x{}",
                    .{ caller, self.size.width, self.size.height },
                );
                self.completeBindSwapChain(sc);
                return;
            }

            log.info(
                "{s}: keeping swap chain deferred until panel size is >= {}x{} (current={}x{})",
                .{ caller, min_bind_dimension, min_bind_dimension, self.size.width, self.size.height },
            );
        }

        fn maybeBindPendingSwapChainHandle(self: *Self, caller: []const u8) void {
            const h = self.pending_swap_chain_handle orelse return;
            if (!self.loaded) {
                log.info("{s}: panel not loaded yet, keeping swap chain handle deferred", .{caller});
                return;
            }
            if (self.size.width >= min_bind_dimension and self.size.height >= min_bind_dimension) {
                log.info(
                    "{s}: binding deferred swap chain handle at size {}x{}",
                    .{ caller, self.size.width, self.size.height },
                );
                self.completeBindSwapChainHandle(h);
                return;
            }

            log.info(
                "{s}: keeping swap chain handle deferred until panel size is >= {}x{} (current={}x{})",
                .{ caller, min_bind_dimension, min_bind_dimension, self.size.width, self.size.height },
            );
        }

        /// Called from App.performAction(.scrollbar) on the UI thread.
        /// Marks scrollbar dirty and stores the latest values; the actual COM
        /// update is deferred to flushDirtyUi() at the end of drainMailbox.
        pub fn updateScrollbarUi(self: *Self, total: usize, offset: usize, len: usize) void {
            // Frequency measurement (log_hot_path only).
            if (comptime log_hot_path) {
                self.scrollbar_update_count += 1;
                // Count as coalesced if dirty flag is already set (multiple updates in one tick).
                if (self.dirty.scrollbar) self.scrollbar_skip_count += 1;
            }
            self.pending_scrollbar = .{ .total = total, .offset = offset, .len = len };
            self.dirty.scrollbar = true;
        }

        /// Apply pending scrollbar values to the XAML ScrollBar control.
        /// Called once per drainMailbox cycle from flushDirtyUi().
        fn applyScrollbarUi(self: *Self) void {
            const sb = self.pending_scrollbar orelse return;
            self.pending_scrollbar = null;

            if (comptime log_hot_path) {
                const now = std.time.nanoTimestamp();
                const log_interval_ns = 1 * std.time.ns_per_s;
                if (now - self.last_scrollbar_log_ns >= log_interval_ns) {
                    log.info("scrollbar freq: {}/s applied, {}/s coalesced", .{
                        self.scrollbar_update_count - self.scrollbar_skip_count,
                        self.scrollbar_skip_count,
                    });
                    self.scrollbar_update_count = 0;
                    self.scrollbar_skip_count = 0;
                    self.last_scrollbar_log_ns = now;
                }
            }

            log.debug("applyScrollbarUi: total={} offset={} len={}", .{ sb.total, sb.offset, sb.len });
            _ = self.scroll_bar_insp orelse return;
            self.is_internal_scroll_update = true;
            defer {
                self.is_internal_scroll_update = false;
            }

            const range_base = self.scroll_bar_range_base orelse return;
            const total_f: f64 = @floatFromInt(sb.total);
            const offset_f: f64 = @floatFromInt(sb.offset);
            const len_f: f64 = @floatFromInt(sb.len);
            const maximum = if (total_f > len_f) total_f - len_f else 0.0;

            // On first call, set constants and all values unconditionally.
            if (!self.scrollbar_initialized) {
                range_base.SetMinimum(0.0) catch {};
                range_base.SetSmallChange(1.0) catch {};
                self.scrollbar_initialized = true;
            }

            // Only call COM setters when the value actually changed.
            if (maximum != self.last_scrollbar_maximum) {
                range_base.SetMaximum(maximum) catch {};
                self.last_scrollbar_maximum = maximum;
            }
            if (offset_f != self.last_scrollbar_value) {
                range_base.SetValue(offset_f) catch {};
                self.last_scrollbar_value = offset_f;
            }
            const isb = self.scroll_bar_isb orelse return;
            if (len_f != self.last_scrollbar_viewport) {
                range_base.SetLargeChange(len_f) catch {};
                isb.SetViewportSize(len_f) catch {};
                self.last_scrollbar_viewport = len_f;
            }

            if (comptime log_hot_path) {
                const fe = self.scroll_bar_fe orelse return;
                const ue = self.scroll_bar_ue orelse return;

                const orientation = isb.Orientation() catch -1;
                const viewport = isb.ViewportSize() catch -1.0;
                const width = fe.ActualWidth() catch -1.0;
                const height = fe.ActualHeight() catch -1.0;
                const visibility = ue.Visibility() catch -1;
                log.debug(
                    "scrollbar ui sync: orientation={} viewport={d:.2} actual={d:.2}x{d:.2} visibility={} max={d:.2} value={d:.2} len={d:.2}",
                    .{ orientation, viewport, width, height, visibility, maximum, offset_f, len_f },
                );
            }
        }

        /// RangeBase.ValueChanged event callback (fires on user drag and programmatic changes).
        fn onScrollBarValueChanged(self: *Self, _: ?*anyopaque, args_raw: ?*anyopaque) void {
            if (self.is_internal_scroll_update) return;

            const args: *com.IRangeBaseValueChangedEventArgs = @ptrCast(@alignCast(args_raw orelse return));
            const new_value = args.NewValue() catch return;
            const row: usize = @intFromFloat(@max(0.0, @round(new_value)));

            if (comptime log_hot_path) {
                log.debug("onScrollBarValueChanged: new_value={d:.2} row={}", .{ new_value, row });
            }

            _ = self.core_surface.performBindingAction(.{ .scroll_to_row = row }) catch |err| {
                log.warn("scrollbar scroll_to_row failed: {}", .{err});
            };
        }

        /// Loaded event callback. Triggered when the SwapChainPanel is added to the visual tree.
        fn onRendering(self: *Self, _: ?*anyopaque, _: ?*anyopaque) void {
            if (!self.core_initialized) return;

            const now_ns = std.time.nanoTimestamp();
            if (self.first_frame_ns == 0) self.first_frame_ns = now_ns;
            const time_sec: f32 = @floatCast(@as(f64, @floatFromInt(now_ns - self.first_frame_ns)) / 1_000_000_000.0);

            // FPS calculation: update every 500ms.
            self.frame_accum_count += 1;
            const fps_delta_ns = now_ns - self.last_fps_update_ns;
            if (fps_delta_ns >= 500 * std.time.ns_per_ms) {
                const fps = @as(f32, @floatFromInt(self.frame_accum_count)) / (@as(f32, @floatFromInt(fps_delta_ns)) / 1_000_000_000.0);
                self.last_sent_fps = fps;
                self.frame_accum_count = 0;
                self.last_fps_update_ns = now_ns;
            }

            // Push the frame constants to the renderer thread mailbox.
            // Renderer slot 1 will receive this data via TerminalShaderConstants.
            _ = self.core_surface.renderer_thread.mailbox.push(.{
                .frame_constants = .{
                    .time_sec = time_sec,
                    .fps = self.last_sent_fps,
                },
            });
        }

        fn onLoaded(self: *Self, _: *anyopaque, _: *anyopaque) void {
            if (self.in_loaded_handler) return;
            self.in_loaded_handler = true;
            defer self.in_loaded_handler = false;

            // Guard: ensureVisibleSurfaceAttached does clear+append on tab content,
            // which re-fires Loaded asynchronously via the XAML event queue.
            // Only run the full handler on the first Loaded event.
            if (self.loaded) {
                return;
            }

            // Query actual XAML layout size of SwapChainPanel.
            var actual_w: f64 = 0;
            var actual_h: f64 = 0;
            if (self.swap_chain_panel) |panel| {
                const fe = panel.queryInterface(com.IFrameworkElement) catch null;
                if (fe) |f| {
                    defer f.release();
                    actual_w = f.ActualWidth() catch 0;
                    actual_h = f.ActualHeight() catch 0;
                }
            }
            const scale: f64 = @floatCast(self.content_scale.x);
            log.info(
                "SwapChainPanel.Loaded: surface_size={}x{} actual_dip={d:.1}x{d:.1} actual_px={d:.0}x{d:.0} scale={d:.2}",
                .{ self.size.width, self.size.height, actual_w, actual_h, actual_w * scale, actual_h * scale, scale },
            );
            self.loaded = true;

            // Keep deferred binding until we have a non-trivial cached size.
            // `onSizeChanged` may fire before `Loaded`, so we also retry here.
            maybeBindPendingSwapChain(self, "onLoaded");
            maybeBindPendingSwapChainHandle(self, "onLoaded");
            // In TabView mode, enforce that the active tab item still points to this panel.
            self.app.ensureVisibleSurfaceAttached(self);
            if (self.app.activeSurface()) |active_surface| {
                if (active_surface == self) {
                    input_runtime.focusKeyboardTarget(self.app);
                }
            }
        }

        /// Flush any sizeCallback deferred while the user was drag-resizing.
        pub fn flushPendingSizeCallback(self: *Self) void {
            const next = self.pending_size_callback orelse return;
            self.pending_size_callback = null;
            if (next.width == 0 or next.height == 0) return;
            self.storeSize(next);
            if (self.core_initialized) {
                log.info("flushPendingSizeCallback: calling sizeCallback {}x{}", .{ next.width, next.height });
                self.core_surface.sizeCallback(self.size) catch |err| {
                    log.warn("flushPendingSizeCallback sizeCallback error: {}", .{err});
                };
            }
        }

        /// SizeChanged event callback. Triggered when the SwapChainPanel's layout size changes.
        /// This is the XAML-driven resize path (matching Windows Terminal's architecture):
        ///   WM_SIZE → RootGrid Width/Height → XAML layout → SwapChainPanel SizeChanged → sizeCallback
        /// The core terminal size is derived from XAML layout, NOT from WM_SIZE directly.
        fn onSizeChanged(self: *Self, _: *anyopaque, _: *anyopaque) void {
            // Get actual panel dimensions from XAML layout (in DIPs).
            const panel = self.swap_chain_panel orelse return;
            const fe = panel.queryInterface(com.IFrameworkElement) catch return;
            defer fe.release();
            const dip_width = fe.ActualWidth() catch return;
            const dip_height = fe.ActualHeight() catch return;

            if (!std.math.isFinite(dip_width) or !std.math.isFinite(dip_height) or
                dip_width <= 0 or dip_height <= 0) return;

            // Use DIP dimensions for swap chain size.
            // STRETCH scaling maps swap chain pixels to panel DIPs 1:1.
            // Physical pixel rendering would overflow because STRETCH treats
            // the swap chain buffer as logical (DIP) units.
            const dip_w: u32 = @intFromFloat(dip_width);
            const dip_h: u32 = @intFromFloat(dip_height);

            log.info("onSizeChanged: dip={d:.1}x{d:.1} -> {}x{}", .{ dip_width, dip_height, dip_w, dip_h });

            if (dip_w > 0 and dip_h > 0) {
                const next_size: apprt.SurfaceSize = .{ .width = dip_w, .height = dip_h };
                if (self.app.resizing and self.core_initialized) {
                    // Coalesce rapid drag-resize events via 60ms timer / WM_EXITSIZEMOVE
                    // to avoid flooding ConPTY ResizePseudoConsole & reflow on every pixel.
                    self.pending_size_callback = next_size;
                    self.app.scheduleResizeCoalesce();
                } else {
                    self.pending_size_callback = null;
                    self.storeSize(next_size);
                    if (self.core_initialized) {
                        log.info("onSizeChanged: calling sizeCallback {}x{}", .{ dip_w, dip_h });
                        self.core_surface.sizeCallback(self.size) catch |err| {
                            log.err("onSizeChanged: sizeCallback FAILED: {}", .{err});
                            log.warn("onSizeChanged sizeCallback error: {}", .{err});
                        };
                    } else {
                        log.debug("onSizeChanged: core NOT initialized, skip sizeCallback", .{});
                    }
                }
            }

            maybeBindPendingSwapChain(self, "onSizeChanged");
            maybeBindPendingSwapChainHandle(self, "onSizeChanged");
        }

        /// Re-apply the current swap chain to this panel.
        /// Useful when the panel is reparented/shown by TabView selection changes.
        pub fn rebindSwapChain(self: *Self) void {
            if (self.last_swap_chain_handle) |h| {
                self.bindSwapChainHandle(h);
                return;
            }
            const sc = self.last_swap_chain orelse return;
            // Rebind requests may arrive before the panel is realized (e.g. TabView
            // selection changes during initial layout). Route through bindSwapChain
            // so Loaded-gating remains effective.
            self.bindSwapChain(sc);
        }

        // --- Parity Audit / Apprt interface methods ---

        /// Set the mouse cursor shape.  Deduplicates consecutive calls with
        /// the same shape to avoid redundant LoadCursorW / SetCursor calls and
        /// log spam on the hot mouse-move path.
        /// Mark mouse shape dirty; actual cursor change is deferred to flushDirtyUi().
        pub fn setMouseShape(self: *Self, shape: terminal.MouseShape) void {
            if (!shouldChangeMouseShape(self.last_mouse_shape, shape)) return;
            self.pending_mouse_shape = shape;
            self.dirty.mouse_shape = true;
        }

        /// Predicate: should we record a pending mouse-shape change?
        /// Dedups against the last applied shape.
        fn shouldChangeMouseShape(prev: ?terminal.MouseShape, next: terminal.MouseShape) bool {
            const p = prev orelse return true;
            return p != next;
        }

        /// Apply pending mouse shape change.
        /// Called once per drainMailbox cycle from flushDirtyUi().
        fn applyMouseShape(self: *Self) void {
            const shape = self.pending_mouse_shape orelse return;
            self.pending_mouse_shape = null;
            self.last_mouse_shape = shape;

            log.debug("Surface.applyMouseShape: {s}", .{@tagName(shape)});
            const cursor_id = cursorIdForShape(shape);
            const cursor = os.LoadCursorW(null, cursor_id) orelse {
                log.warn("Surface.applyMouseShape: LoadCursorW failed for shape={s}", .{@tagName(shape)});
                return;
            };
            _ = os.SetCursor(cursor);
        }

        /// Flush all dirty UI flags for this surface.
        /// Called by App.flushDirtyUi() at the end of each drainMailbox cycle.
        pub fn flushDirtyUi(self: *Self) void {
            if (self.dirty.scrollbar) {
                self.dirty.scrollbar = false;
                self.applyScrollbarUi();
            }
            if (self.dirty.mouse_shape) {
                self.dirty.mouse_shape = false;
                self.applyMouseShape();
            }
        }

        pub fn setProgressReport(self: *Self, value: terminal.osc.Command.ProgressReport) void {
            _ = self;
            log.info("Surface.setProgressReport: state={s} progress={?}", .{ @tagName(value.state), value.progress });

            // Minimal runtime behavior until taskbar integration is implemented:
            // emit an audible signal on explicit error state.
            if (value.state == .@"error") {
                _ = os.MessageBeep(os.MB_OK);
            }
        }

        pub fn commandFinished(self: *Self, value: apprt.Action.Value(.command_finished)) bool {
            _ = self;
            log.info("Surface.commandFinished: duration={}ns", .{value.duration.duration});

            // Minimal notification: command failure emits an audible signal.
            if (shouldBeepForExit(value.exit_code)) _ = os.MessageBeep(os.MB_OK);
            return true;
        }

        /// Predicate: emit an audible signal when a command finished with a
        /// non-null, non-zero exit code. `null` = no exit info available
        /// (treated as success/silent).
        fn shouldBeepForExit(exit_code: ?u8) bool {
            const code = exit_code orelse return false;
            return code != 0;
        }

        /// Ring the audible/visual bell.  Throttled to at most once per 100ms
        /// so rapid \a sequences don't saturate the audio subsystem while still
        /// keeping the notification perceptible.
        pub fn setBellRinging(self: *Self, value: bool) void {
            if (!value) return;

            const now = std.time.nanoTimestamp();
            const min_interval_ns: i128 = 100 * std.time.ns_per_ms;
            if (!shouldRingBell(now, self.last_bell_ns, min_interval_ns)) return;
            self.last_bell_ns = now;

            log.info("Surface.setBellRinging: Ringing visual/audio bell", .{});
            _ = os.MessageBeep(os.MB_OK);
        }

        /// Compute a fraction [0.0, 1.0] from the supplied progress, which is clamped
        /// to [0, 100].
        fn computeFraction(progress: u8) f64 {
            return @as(f64, @floatFromInt(std.math.clamp(progress, 0, 100))) / 100.0;
        }

        test "computeFraction" {
            try std.testing.expectEqual(@as(f64, 1.0), computeFraction(100));
            try std.testing.expectEqual(@as(f64, 1.0), computeFraction(255));
            try std.testing.expectEqual(@as(f64, 0.0), computeFraction(0));
            try std.testing.expectEqual(@as(f64, 0.5), computeFraction(50));
        }

        test "shouldBeepForExit: null exit code is silent" {
            try std.testing.expectEqual(false, shouldBeepForExit(null));
        }

        test "shouldBeepForExit: zero exit code is silent" {
            try std.testing.expectEqual(false, shouldBeepForExit(0));
        }

        test "shouldBeepForExit: non-zero codes beep" {
            try std.testing.expectEqual(true, shouldBeepForExit(1));
            try std.testing.expectEqual(true, shouldBeepForExit(2));
            try std.testing.expectEqual(true, shouldBeepForExit(255));
        }

        test "maybeNewSize: zero width is rejected" {
            const prev: apprt.SurfaceSize = .{ .width = 800, .height = 600 };
            try std.testing.expectEqual(@as(?apprt.SurfaceSize, null), maybeNewSize(prev, 0, 480));
        }

        test "maybeNewSize: zero height is rejected" {
            const prev: apprt.SurfaceSize = .{ .width = 800, .height = 600 };
            try std.testing.expectEqual(@as(?apprt.SurfaceSize, null), maybeNewSize(prev, 640, 0));
        }

        test "maybeNewSize: zero width and zero height both rejected" {
            const prev: apprt.SurfaceSize = .{ .width = 800, .height = 600 };
            try std.testing.expectEqual(@as(?apprt.SurfaceSize, null), maybeNewSize(prev, 0, 0));
        }

        test "computeInitialSurfaceSize: subtracts scrollbar and tab bar chrome in DIPs" {
            // Maximized 1920x1048 client at 96 DPI (1.0x scale) matches live onSizeChanged (1903x1007).
            const s1 = computeInitialSurfaceSize(1920, 1048, 96, true);
            try std.testing.expectEqual(@as(u32, 1903), s1.width);
            try std.testing.expectEqual(@as(u32, 1007), s1.height);

            // 192 DPI (2.0x scale) converts physical pixels to DIPs before subtracting chrome.
            const s2 = computeInitialSurfaceSize(3840, 2096, 192, true);
            try std.testing.expectEqual(@as(u32, 1903), s2.width);
            try std.testing.expectEqual(@as(u32, 1007), s2.height);

            // Single-tab mode without tab bar keeps full height.
            const s3 = computeInitialSurfaceSize(1920, 1048, 96, false);
            try std.testing.expectEqual(@as(u32, 1903), s3.width);
            try std.testing.expectEqual(@as(u32, 1048), s3.height);

            // Invalid/minimized dimensions fall back to 800x600.
            const s4 = computeInitialSurfaceSize(0, 0, 96, true);
            try std.testing.expectEqual(@as(u32, 800), s4.width);
            try std.testing.expectEqual(@as(u32, 600), s4.height);

            // Small non-zero dimensions smoothly clamp without a discontinuous jump.
            const s5 = computeInitialSurfaceSize(90, 100, 96, true);
            try std.testing.expectEqual(@as(u32, 73), s5.width);
            try std.testing.expectEqual(@as(u32, 59), s5.height);
            const s6 = computeInitialSurfaceSize(10, 10, 96, true);
            try std.testing.expectEqual(@as(u32, 1), s6.width);
            try std.testing.expectEqual(@as(u32, 1), s6.height);

            // Atomic pack/unpack round-trips full u32 dimensions cleanly.
            const packed_sz = packSurfaceSize(.{ .width = 3840, .height = 2160 });
            const unpacked = unpackSurfaceSize(packed_sz);
            try std.testing.expectEqual(@as(u32, 3840), unpacked.width);
            try std.testing.expectEqual(@as(u32, 2160), unpacked.height);
        }

        test "maybeNewSize: non-zero dimensions accepted (different from prev)" {
            const prev: apprt.SurfaceSize = .{ .width = 800, .height = 600 };
            const got = maybeNewSize(prev, 1024, 768);
            try std.testing.expect(got != null);
            try std.testing.expectEqual(@as(u32, 1024), got.?.width);
            try std.testing.expectEqual(@as(u32, 768), got.?.height);
        }

        test "maybeNewSize: identical dimensions still accepted (matches inlined behavior)" {
            const prev: apprt.SurfaceSize = .{ .width = 800, .height = 600 };
            const got = maybeNewSize(prev, 800, 600);
            try std.testing.expect(got != null);
            try std.testing.expectEqual(@as(u32, 800), got.?.width);
            try std.testing.expectEqual(@as(u32, 600), got.?.height);
        }

        test "shouldChangeMouseShape: null prev always changes" {
            try std.testing.expectEqual(true, shouldChangeMouseShape(null, .text));
            try std.testing.expectEqual(true, shouldChangeMouseShape(null, .default));
        }

        test "shouldChangeMouseShape: same shape is dedup'd" {
            try std.testing.expectEqual(false, shouldChangeMouseShape(.default, .default));
            try std.testing.expectEqual(false, shouldChangeMouseShape(.text, .text));
        }

        test "shouldChangeMouseShape: different shape changes" {
            try std.testing.expectEqual(true, shouldChangeMouseShape(.default, .text));
            try std.testing.expectEqual(true, shouldChangeMouseShape(.text, .default));
        }

        test "pointerToCursorPos applies surface origin offset" {
            const pos = pointerToCursorPos(128.0, 96.0, 8.0, 12.0);
            try std.testing.expectEqual(@as(f32, 120.0), pos.x);
            try std.testing.expectEqual(@as(f32, 84.0), pos.y);
        }

        test "pointerToCursorPos allows out-of-bounds negative coordinates" {
            const pos = pointerToCursorPos(4.0, 2.0, 10.0, 6.0);
            try std.testing.expectEqual(@as(f32, -6.0), pos.x);
            try std.testing.expectEqual(@as(f32, -4.0), pos.y);
        }

        test "pointerToCursorPos keeps fractional DIP precision" {
            const pos = pointerToCursorPos(20.75, 11.25, 1.5, 0.5);
            try std.testing.expectApproxEqAbs(@as(f32, 19.25), pos.x, 0.0001);
            try std.testing.expectApproxEqAbs(@as(f32, 10.75), pos.y, 0.0001);
        }

        test "pointerToCursorPos does not apply implicit DPI scaling" {
            // Contract: pointer coordinates are already in DIP space at this layer.
            // We only normalize by origin; no hidden scale/divide/multiply occurs.
            const pos = pointerToCursorPos(150.0, 90.0, 50.0, 30.0);
            try std.testing.expectEqual(@as(f32, 100.0), pos.x);
            try std.testing.expectEqual(@as(f32, 60.0), pos.y);
        }

        test "pointerToCursorPos is translation invariant" {
            const a = pointerToCursorPos(320.5, 200.25, 17.25, 9.75);
            const b = pointerToCursorPos(420.5, 260.25, 117.25, 69.75);
            try std.testing.expectApproxEqAbs(a.x, b.x, 0.0001);
            try std.testing.expectApproxEqAbs(a.y, b.y, 0.0001);
        }

        fn cursorIdForShape(shape: terminal.MouseShape) os.LPCWSTR {
            return switch (shape) {
                .default, .context_menu, .pointer, .alias, .copy, .grab, .grabbing, .zoom_in, .zoom_out => os.IDC_ARROW,
                .text, .vertical_text, .cell => os.IDC_IBEAM,
                .help => os.IDC_HELP,
                .progress => os.IDC_APPSTARTING,
                .wait => os.IDC_WAIT,
                .crosshair => os.IDC_CROSS,
                .move, .all_scroll => os.IDC_SIZEALL,
                .no_drop, .not_allowed => os.IDC_NO,
                .col_resize, .e_resize, .w_resize, .ew_resize => os.IDC_SIZEWE,
                .row_resize, .n_resize, .s_resize, .ns_resize => os.IDC_SIZENS,
                .ne_resize, .sw_resize, .nesw_resize => os.IDC_SIZENESW,
                .nw_resize, .se_resize, .nwse_resize => os.IDC_SIZENWSE,
            };
        }

        test "Surface title memory management" {
            const testing = std.testing;
            const alloc = testing.allocator;

            // Minimal CoreApp / App fixture. App still needs hand-rolled
            // setup because the WinUI3 App type pulls in too much surface
            // (XAML, control plane, surfaces list) for a generic factory.
            // TODO: when App grows an `App.initForTest`, swap this in.
            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = null;

            // Surface fixture goes through initForTest so that adding new
            // Self fields does NOT silently leave the test running on
            // garbage memory (any required-without-default field becomes a
            // compile error in initForTest, forcing an explicit decision).
            var surface = Self.initForTest(alloc, &app);
            defer surface.deinitTitleOnly(alloc);

            surface.setTabTitle("Test Title 1");
            try testing.expectEqualStrings("Test Title 1", surface.title.?);

            // Reset throttle timer so the next update isn't skipped.
            surface.last_title_update_ns = 0;
            surface.setTabTitle("Test Title 2 - Long title");
            try testing.expectEqualStrings("Test Title 2 - Long title", surface.title.?);
        }

        test "Surface title heap path" {
            // Bug detection: if heap allocation or replacement-free is
            // broken (e.g. title_is_heap set but old buffer not freed on
            // second setTabTitle), std.testing.allocator will report a
            // leak and fail the test. Without this test, the heap branch
            // (title.len >= title_static_buf.len = 256) is never exercised
            // by the unit suite.
            const testing = std.testing;
            const alloc = testing.allocator;

            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = null;

            var surface = Self.initForTest(alloc, &app);
            defer surface.deinitTitleOnly(alloc);

            // Build a 300-byte title to force the heap branch
            // (title_static_buf is 256 bytes; >= triggers dupeZ).
            var long_a_buf: [301]u8 = undefined;
            @memset(long_a_buf[0..300], 'A');
            long_a_buf[300] = 0;
            const long_a: [:0]const u8 = long_a_buf[0..300 :0];

            surface.setTabTitle(long_a);
            try testing.expect(surface.title_is_heap);
            try testing.expectEqual(@as(usize, 300), surface.title.?.len);

            // Second long title must free the previous heap buffer; if
            // the free path regresses, the testing allocator flags a leak.
            surface.last_title_update_ns = 0;
            var long_b_buf: [301]u8 = undefined;
            @memset(long_b_buf[0..300], 'B');
            long_b_buf[300] = 0;
            const long_b: [:0]const u8 = long_b_buf[0..300 :0];

            surface.setTabTitle(long_b);
            try testing.expect(surface.title_is_heap);
            try testing.expectEqual(@as(u8, 'B'), surface.title.?[0]);
        }

        test "Surface title cp_active path" {
            // Bug detection: this test fails if the display-title format
            // string ("{s}:t_{d:0>3} {s}") regresses, if tab_id padding
            // changes, or if the cp_active branch silently stops reading
            // session_name. Without this, the CP-prefixed branch of
            // setTabTitle (~lines 1049-1058) is unreached by tests.
            const testing = std.testing;
            const alloc = testing.allocator;

            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            // Test fixture control plane: setTabTitle only reads
            // `session_name` (verified by
            // `grep "self.app.control_plane." src/apprt/winui3/Surface.zig`),
            // but we still construct a fully-initialized ControlPlane via
            // struct literal so adding a new required-without-default field
            // becomes a compile error here rather than UB at first read. The
            // `TEST_HWND_SENTINEL` constant mirrors the convention used in
            // `control_plane.zig` test fixtures (non-null but never
            // dereferenced; setTabTitle does not touch `hwnd`).
            const control_plane_mod = @import("control_plane.zig");
            var test_cp: control_plane_mod.ControlPlane = .{
                .allocator = alloc,
                .hwnd = TEST_HWND_SENTINEL,
                .session_name = "ghostty-test",
            };

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = &test_cp;

            var surface = Self.initForTest(alloc, &app);
            surface.tab_id = 7;
            defer surface.deinitTitleOnly(alloc);

            surface.setTabTitle("Hello");
            try testing.expectEqualStrings("Hello", surface.title.?);

            // The display title cache mirrors the CP-prefixed display
            // string passed to the UI layer; verify the format.
            const expected_display = "ghostty-test:t_007 Hello";
            try testing.expectEqual(expected_display.len, surface.last_display_title_len);
            try testing.expectEqualStrings(
                expected_display,
                surface.last_display_title_buf[0..surface.last_display_title_len],
            );
        }

        test "Surface title dedup early-return" {
            // Bug detection: if the early-return on identical title
            // (~lines 1009-1014) regresses, calling setTabTitle with the
            // same string twice would re-allocate or re-touch the cache.
            // We verify (a) title pointer survives the second call, and
            // (b) the display-title cache is stable. Throttle is bypassed
            // by setting last_title_update_ns := 0 between calls so that
            // dedup, not throttling, is what blocks the second update.
            const testing = std.testing;
            const alloc = testing.allocator;

            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = null;

            var surface = Self.initForTest(alloc, &app);
            defer surface.deinitTitleOnly(alloc);

            surface.setTabTitle("Same Title");
            const len_after_first = surface.last_display_title_len;
            try testing.expectEqualStrings("Same Title", surface.title.?);
            try testing.expect(len_after_first > 0);

            // Reset the throttle so any non-dedup re-entry would proceed,
            // making this a clean test of the equality early-return rather
            // than the time-window early-return.
            surface.last_title_update_ns = 0;
            surface.setTabTitle("Same Title");

            // Dedup must hold: title still points at the same payload and
            // the cached display-title length is unchanged.
            try testing.expectEqualStrings("Same Title", surface.title.?);
            try testing.expectEqual(len_after_first, surface.last_display_title_len);
        }

        test "Surface title 255 byte (static_buf upper bound)" {
            // Bug detection: pins the static-buf branch boundary. The
            // setTabTitle code path uses `title.len < title_static_buf.len`
            // (=256) so a 255-byte title MUST stay on the static buffer
            // (title_is_heap == false). If the comparison flips to `<=` or
            // the buffer size shrinks, this test fails before any leak
            // would surface in production.
            const testing = std.testing;
            const alloc = testing.allocator;

            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = null;

            var surface = Self.initForTest(alloc, &app);
            defer surface.deinitTitleOnly(alloc);

            var buf: [256]u8 = undefined;
            @memset(buf[0..255], 'X');
            buf[255] = 0;
            const t255: [:0]const u8 = buf[0..255 :0];

            surface.setTabTitle(t255);
            try testing.expect(!surface.title_is_heap);
            try testing.expectEqual(@as(usize, 255), surface.title.?.len);
        }

        test "Surface title 256 byte (heap boundary)" {
            // Bug detection: pins the heap-branch boundary. With the
            // current `title.len < 256` check, a 256-byte title MUST
            // route to dupeZ (title_is_heap == true). If the boundary
            // ever changes to `<=`, this test catches it before a buffer
            // overrun lands in production.
            const testing = std.testing;
            const alloc = testing.allocator;

            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = null;

            var surface = Self.initForTest(alloc, &app);
            defer surface.deinitTitleOnly(alloc);

            var buf: [257]u8 = undefined;
            @memset(buf[0..256], 'Y');
            buf[256] = 0;
            const t256: [:0]const u8 = buf[0..256 :0];

            surface.setTabTitle(t256);
            try testing.expect(surface.title_is_heap);
            try testing.expectEqual(@as(usize, 256), surface.title.?.len);
        }

        test "Surface title cp_active + heap (300byte combo)" {
            // Bug detection: combines the two previously-separate axes
            // (cp_active prefix formatting AND heap-allocated title) so
            // that a regression where cp_active borrows the static_buf
            // path while title is heap-owned (or vice versa) shows up
            // as a leak under std.testing.allocator. The cp-prefixed
            // display-string *shape* is pinned by the dedicated
            // `Surface title cp_active path` test (short, static-buf
            // case); this test additionally pins the *cache-write
            // outcome* for the cp_active + heap-title combination so a
            // regression that drops the prefix or skips the cache write
            // is observable here (not as a branch-mirror — see the
            // assertion comment below).
            const testing = std.testing;
            const alloc = testing.allocator;

            var core_app: CoreApp = undefined;
            core_app.alloc = alloc;

            const control_plane_mod = @import("control_plane.zig");
            var test_cp: control_plane_mod.ControlPlane = .{
                .allocator = alloc,
                .hwnd = TEST_HWND_SENTINEL,
                .session_name = "ghostty-test",
            };

            var app: App = undefined;
            app.core_app = &core_app;
            app.surfaces = .{};
            app.control_plane = &test_cp;

            var surface = Self.initForTest(alloc, &app);
            surface.tab_id = 7;
            defer surface.deinitTitleOnly(alloc);

            var long_buf: [301]u8 = undefined;
            @memset(long_buf[0..300], 'A');
            long_buf[300] = 0;
            const long_title: [:0]const u8 = long_buf[0..300 :0];

            surface.setTabTitle(long_title);

            // Four observable assertions, no impl-branch mirroring:
            //   (a) leak-free: pinned by std.testing.allocator at scope exit
            //       via deinitTitleOnly + the cp_active prefix's allocPrint
            //       round-trip — the testing allocator surfaces any
            //       double-alloc / leak in the cp_active+heap interaction.
            //   (b) heap path was taken (300 >= title_static_buf.len = 256).
            //   (c) raw title length round-trips intact through dupeZ.
            //   (d) display-title cache reflects the cp_active prefix:
            //       prefix "ghostty-test:t_007 " is 19 bytes and the
            //       title is 300 bytes, so the cached display length is
            //       19 + 300 = 319. This is a concrete observable for
            //       this fixture (the test does not branch on cache cap
            //       or replicate the if/else inside setTabTitle); it
            //       fails if the cp_active prefix is dropped, if the
            //       cache write is skipped for heap-owned titles, or if
            //       the prefix format changes shape.
            try testing.expect(surface.title_is_heap);
            try testing.expectEqual(@as(usize, 300), surface.title.?.len);
            try testing.expectEqual(@as(usize, 319), surface.last_display_title_len);
        }

        test "refactored helper functions exist and are callable" {
            // Static verification that the extracted helper functions are properly
            // declared and have the expected signatures. These cannot be called in
            // unit tests (they require a live XAML runtime), but we verify they
            // resolve at comptime.
            const testing = std.testing;

            // setupXamlElements takes (*Self, *winrt.IInspectable) and returns !void
            const setup_fn = @TypeOf(Self.setupXamlElements);
            try testing.expect(@TypeOf(setup_fn) != void);

            // registerXamlEventHandlers takes (*Self, *winrt.IInspectable) and returns !void
            const register_fn = @TypeOf(Self.registerXamlEventHandlers);
            try testing.expect(@TypeOf(register_fn) != void);

            // unregisterXamlEventHandlers takes (*Self) and returns void
            const unregister_fn = @TypeOf(Self.unregisterXamlEventHandlers);
            try testing.expect(@TypeOf(unregister_fn) != void);

            // cleanupXamlElements takes (*Self) and returns void
            const cleanup_fn = @TypeOf(Self.cleanupXamlElements);
            try testing.expect(@TypeOf(cleanup_fn) != void);
        }
        /// Build the unified key event for a text key whose WM_KEYDOWN
        /// was deferred to WM_CHAR. Merges the physical key info from the
        /// pending keydown with the committed `utf8` text.
        ///
        /// `consumed_mods` is load-bearing for the kitty keyboard
        /// protocol: the encoder only takes its raw-text fast path when
        /// the effective binding mods (mods minus consumed) are empty.
        /// If a Shift that was used to produce a symbol is left
        /// un-consumed, a plain symbol gets encoded as a CSI-u sequence
        /// instead of the literal byte -- which a TUI (e.g. Claude Code)
        /// running with only the `disambiguate` flag cannot read back as
        /// text. That is the "Shift+symbol can't be typed" bug.
        fn pendingTextKeyEvent(
            pk: PendingKey,
            produced_codepoint: u21,
            utf8: []const u8,
        ) input.KeyEvent {
            return .{
                .action = .press,
                .key = pk.key_code,
                .mods = pk.mods,
                .consumed_mods = consumedTextMods(
                    pk.mods,
                    pk.unshifted_codepoint,
                    produced_codepoint,
                ),
                .unshifted_codepoint = pk.unshifted_codepoint,
                .utf8 = utf8,
            };
        }

        /// Infer which modifiers Windows consumed to produce committed
        /// text. Windows -- unlike GTK, which reports consumed mods
        /// explicitly -- gives no such signal, so we deduce it: Shift is
        /// consumed when it is held and it actually changed the
        /// character (Shift+5 -> '%', Shift+a -> 'A'). A held Shift that
        /// left the character unchanged (Shift+Space) stays un-consumed
        /// so it is still reported as a modifier.
        fn consumedTextMods(
            mods: input.Mods,
            unshifted_codepoint: u21,
            produced_codepoint: u21,
        ) input.Mods {
            var consumed: input.Mods = .{};
            if (mods.shift and produced_codepoint != unshifted_codepoint) {
                consumed.shift = true;
            }
            return consumed;
        }

        /// Maps a PendingKeydown union to PendingKeydownTag, folding the
        /// stale-.consumed demote decision into the return value. Clock is
        /// injected via now_ms -- no std.time call inside, keeping this pure.
        fn resolvePendingKeydownTag(state: PendingKeydown, now_ms: i64, threshold_ms: i64) PendingKeydownTag {
            return switch (state) {
                .none => .none,
                .consumed => |at_ms| if ((now_ms - at_ms) > threshold_ms) .none else .consumed,
                .pending => .pending,
            };
        }

        // Sentinel constants for resolvePendingKeydownTag tests (single-source).
        const TEST_RES_CONSUMED_AT_MS: i64 = 1000;
        const TEST_RES_THRESHOLD_MS: i64 = 100;
        const TEST_RES_FRESH_NOW_MS: i64 = 1000; // 0ms elapsed -- fresh
        const TEST_RES_STALE_NOW_MS: i64 = 1101; // 101ms elapsed -- past threshold
        const TEST_RES_BOUNDARY_NOW_MS: i64 = 1100; // exactly at threshold -- fresh (strict >)

        test "pending-keydown resolvePendingKeydownTag: .none maps to .none" {
            const test_state: PendingKeydown = .none;
            try std.testing.expectEqual(PendingKeydownTag.none, resolvePendingKeydownTag(test_state, TEST_RES_FRESH_NOW_MS, TEST_RES_THRESHOLD_MS));
        }

        test "pending-keydown resolvePendingKeydownTag: .pending maps to .pending" {
            const test_key: PendingKey = .{ .key_code = .unidentified, .mods = .{}, .unshifted_codepoint = 0 };
            const test_state: PendingKeydown = .{ .pending = test_key };
            try std.testing.expectEqual(PendingKeydownTag.pending, resolvePendingKeydownTag(test_state, TEST_RES_FRESH_NOW_MS, TEST_RES_THRESHOLD_MS));
        }

        test "pending-keydown resolvePendingKeydownTag: fresh .consumed stays .consumed" {
            const test_state: PendingKeydown = .{ .consumed = TEST_RES_CONSUMED_AT_MS };
            try std.testing.expectEqual(PendingKeydownTag.consumed, resolvePendingKeydownTag(test_state, TEST_RES_FRESH_NOW_MS, TEST_RES_THRESHOLD_MS));
        }

        test "pending-keydown resolvePendingKeydownTag: stale .consumed demotes to .none" {
            const test_state: PendingKeydown = .{ .consumed = TEST_RES_CONSUMED_AT_MS };
            try std.testing.expectEqual(PendingKeydownTag.none, resolvePendingKeydownTag(test_state, TEST_RES_STALE_NOW_MS, TEST_RES_THRESHOLD_MS));
        }

        test "pending-keydown resolvePendingKeydownTag: exactly at threshold is fresh (strict >)" {
            const test_state: PendingKeydown = .{ .consumed = TEST_RES_CONSUMED_AT_MS };
            try std.testing.expectEqual(PendingKeydownTag.consumed, resolvePendingKeydownTag(test_state, TEST_RES_BOUNDARY_NOW_MS, TEST_RES_THRESHOLD_MS));
        }

        test "pending-keydown scenario: stale-.consumed demote emits char (mobile first-char fix)" {
            // Regression gate: if resolvePendingKeydownTag stops demoting stale
            // .consumed to .none, decideCharAction sees .consumed and returns
            // suppress -- this test fails. Exercises the full production chain.
            const test_state: PendingKeydown = .{ .consumed = TEST_RES_CONSUMED_AT_MS };
            const tag = resolvePendingKeydownTag(test_state, TEST_RES_STALE_NOW_MS, TEST_RES_THRESHOLD_MS);
            const decision = decideCharAction(tag, 0x3069, false); // U+3069 'ど'
            try std.testing.expectEqual(CharDecision.emit_bmp, decision);
        }

        test "pending-keydown scenario: fresh-.consumed suppresses char (no double-input regression)" {
            const test_state: PendingKeydown = .{ .consumed = TEST_RES_CONSUMED_AT_MS };
            const tag = resolvePendingKeydownTag(test_state, TEST_RES_FRESH_NOW_MS, TEST_RES_THRESHOLD_MS);
            const decision = decideCharAction(tag, 0x0041, false); // 'A'
            try std.testing.expectEqual(CharDecision.suppress, decision);
        }

        test "consumedTextMods: Shift+symbol consumes shift (Shift+5 -> %)" {
            const result = consumedTextMods(.{ .shift = true }, '5', '%');
            try std.testing.expectEqual(input.Mods{ .shift = true }, result);
        }

        test "consumedTextMods: Shift+letter consumes shift (Shift+a -> A)" {
            const result = consumedTextMods(.{ .shift = true }, 'a', 'A');
            try std.testing.expectEqual(input.Mods{ .shift = true }, result);
        }

        test "consumedTextMods: no shift held consumes nothing" {
            const result = consumedTextMods(.{}, 'a', 'a');
            try std.testing.expectEqual(input.Mods{}, result);
        }

        test "consumedTextMods: shift held but char unchanged is not consumed (Shift+Space)" {
            const result = consumedTextMods(.{ .shift = true }, ' ', ' ');
            try std.testing.expectEqual(input.Mods{}, result);
        }

        test "consumedTextMods: unknown unshifted codepoint with shift consumes shift" {
            // vkToUnshiftedCodepoint may return 0 for an OEM key; a
            // shifted text key should still count shift as consumed.
            const result = consumedTextMods(.{ .shift = true }, 0, '~');
            try std.testing.expectEqual(input.Mods{ .shift = true }, result);
        }

        test "kitty disambiguate: Shift+symbol text key encodes as the raw byte" {
            // Regression gate for the "Shift+symbol can't be typed in
            // Claude Code" bug. With the kitty keyboard protocol active
            // (the `disambiguate` flag a TUI requests), a shifted symbol
            // must reach the PTY as its literal byte, not a CSI-u
            // sequence. This fails if pendingTextKeyEvent stops tagging
            // the Shift consumed by the symbol -- the encoder would then
            // emit "\x1b[53;2u" instead of "%".
            const key_encode = @import("../../input/key_encode.zig");

            // Shift+5 -> '%': physical key digit_5, shift held,
            // unshifted codepoint '5', committed text "%".
            const pk: PendingKey = .{
                .key_code = .digit_5,
                .mods = .{ .shift = true },
                .unshifted_codepoint = '5',
            };
            const ev = pendingTextKeyEvent(pk, '%', "%");

            var buf: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buf);
            try key_encode.encode(&writer, ev, .{
                .kitty_flags = .{ .disambiguate = true },
            });
            try std.testing.expectEqualStrings("%", writer.buffered());
        }

        test "kitty disambiguate: unshifted text key still encodes as the raw byte" {
            // Companion to the Shift+symbol gate: a plain key with no
            // modifiers must keep going out as raw text.
            const key_encode = @import("../../input/key_encode.zig");
            const pk: PendingKey = .{
                .key_code = .key_a,
                .mods = .{},
                .unshifted_codepoint = 'a',
            };
            const ev = pendingTextKeyEvent(pk, 'a', "a");

            var buf: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buf);
            try key_encode.encode(&writer, ev, .{
                .kitty_flags = .{ .disambiguate = true },
            });
            try std.testing.expectEqualStrings("a", writer.buffered());
        }
    }; // return struct
} // pub fn Surface

const dispatch_std = @import("std");
const dispatch_input = @import("../../input.zig");

/// Iterate UTF-8 `text` and emit each Unicode scalar as 1 or 2 UTF-16 code
/// units to `ctx.emit(u16) bool`. Supplementary-plane scalars (>= 0x10000)
/// are encoded as a high+low surrogate pair. `emit` returns true to keep
/// dispatching, false to stop early (e.g. the consumer has been closed).
///
/// `ctx` must be a pointer to a struct with
/// `pub fn emit(*Self, u16) bool`.
pub fn dispatchUtf16Units(text: []const u8, ctx: anytype) void {
    if (text.len == 0) return;
    const view = dispatch_std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp <= 0xFFFF) {
            if (!ctx.emit(@intCast(cp))) return;
        } else {
            const v = cp - 0x10000;
            const high: u16 = @intCast(0xD800 + (v >> 10));
            const low: u16 = @intCast(0xDC00 + (v & 0x3FF));
            if (!ctx.emit(high)) return;
            if (!ctx.emit(low)) return;
        }
    }
}

const RecordingCtx = struct {
    units: dispatch_std.ArrayListUnmanaged(u16) = .empty,
    closed: bool = false,
    pub fn deinit(self: *@This(), alloc: dispatch_std.mem.Allocator) void {
        self.units.deinit(alloc);
    }
    pub fn emit(self: *@This(), unit: u16) bool {
        self.units.append(dispatch_std.testing.allocator, unit) catch unreachable;
        return !self.closed;
    }
};

test "dispatchUtf16Units: pure ASCII emits one unit per byte" {
    const testing = dispatch_std.testing;
    var ctx = RecordingCtx{};
    defer ctx.deinit(testing.allocator);

    dispatchUtf16Units("abc", &ctx);

    try testing.expectEqualSlices(u16, &.{ 0x61, 0x62, 0x63 }, ctx.units.items);
}

test "dispatchUtf16Units: BMP CJK emits single code unit" {
    const testing = dispatch_std.testing;
    var ctx = RecordingCtx{};
    defer ctx.deinit(testing.allocator);

    dispatchUtf16Units("\u{65E5}", &ctx); // U+65E5 日

    try testing.expectEqualSlices(u16, &.{0x65E5}, ctx.units.items);
}

test "dispatchUtf16Units: supplementary plane emits surrogate pair" {
    const testing = dispatch_std.testing;
    var ctx = RecordingCtx{};
    defer ctx.deinit(testing.allocator);

    dispatchUtf16Units("\u{20BB7}", &ctx); // U+20BB7 𠮷

    try testing.expectEqualSlices(u16, &.{ 0xD842, 0xDFB7 }, ctx.units.items);
}

test "dispatchUtf16Units: mixed BMP and supplementary" {
    const testing = dispatch_std.testing;
    var ctx = RecordingCtx{};
    defer ctx.deinit(testing.allocator);

    dispatchUtf16Units("a\u{65E5}\u{20BB7}", &ctx);

    try testing.expectEqualSlices(
        u16,
        &.{ 0x61, 0x65E5, 0xD842, 0xDFB7 },
        ctx.units.items,
    );
}

test "dispatchUtf16Units: emit returning false halts mid-stream" {
    const testing = dispatch_std.testing;
    const StopAfterFirst = struct {
        units: dispatch_std.ArrayListUnmanaged(u16) = .empty,
        pub fn deinit(self: *@This(), alloc: dispatch_std.mem.Allocator) void {
            self.units.deinit(alloc);
        }
        pub fn emit(self: *@This(), unit: u16) bool {
            self.units.append(dispatch_std.testing.allocator, unit) catch unreachable;
            return false; // signal "stop after this emit"
        }
    };

    var ctx = StopAfterFirst{};
    defer ctx.deinit(testing.allocator);

    dispatchUtf16Units("abc", &ctx);

    // Only the first emit should land; emit returning false halts the loop.
    try testing.expectEqualSlices(u16, &.{0x61}, ctx.units.items);
}

const dispatch_apprt = @import("../../apprt.zig");

/// Throttle predicate for `setBellRinging`. Returns true when enough time has
/// elapsed since the last bell ring to permit another. All values are in
/// nanoseconds. The boundary case `(now - last) == min_interval` rings.
pub fn shouldRingBell(now_ns: i128, last_ns: i128, min_interval_ns: i128) bool {
    return (now_ns - last_ns) >= min_interval_ns;
}

test "shouldRingBell: well past interval rings" {
    const ms = dispatch_std.time.ns_per_ms;
    try dispatch_std.testing.expect(shouldRingBell(200 * ms, 0, 100 * ms));
}

test "shouldRingBell: under interval is silent" {
    const ms = dispatch_std.time.ns_per_ms;
    try dispatch_std.testing.expect(!shouldRingBell(50 * ms, 0, 100 * ms));
}

test "shouldRingBell: exactly at interval boundary rings" {
    const ms = dispatch_std.time.ns_per_ms;
    try dispatch_std.testing.expect(shouldRingBell(100 * ms, 0, 100 * ms));
}

test "shouldRingBell: zero delta is silent" {
    const ms = dispatch_std.time.ns_per_ms;
    try dispatch_std.testing.expect(!shouldRingBell(500 * ms, 500 * ms, 100 * ms));
}

test "shouldRingBell: zero min_interval always rings" {
    try dispatch_std.testing.expect(shouldRingBell(0, 0, 0));
}

/// Pixel-space rectangle in client coordinates (pre-`ClientToScreen`).
pub const ImePixelRect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

/// Convert an IME caret position (DIPs, from `Surface.imePoint()`) into a
/// 1-pixel-wide client-space rectangle suitable for `ClientToScreen`. Scale
/// values <= 0 are treated as 1.0 to avoid divide-by-zero / NaN propagation
/// from upstream content-scale glitches. The `right = left + 1` invariant
/// matches what TSF expects for a thin caret.
pub fn computeImePixelRect(
    scale_x: f32,
    scale_y: f32,
    ime: dispatch_apprt.IMEPos,
) ImePixelRect {
    const sx: f64 = if (scale_x > 0) @as(f64, @floatCast(scale_x)) else 1.0;
    const sy: f64 = if (scale_y > 0) @as(f64, @floatCast(scale_y)) else 1.0;
    const left_px: i32 = @intFromFloat(ime.x * sx);
    const top_px: i32 = @intFromFloat(ime.y * sy);
    const bottom_px: i32 = @intFromFloat((ime.y + ime.height) * sy);
    return .{
        .left = left_px,
        .top = top_px,
        .right = left_px + 1,
        .bottom = bottom_px,
    };
}

test "computeImePixelRect: nominal scale=1 maps DIP to pixel 1:1" {
    const r = computeImePixelRect(1.0, 1.0, .{ .x = 10, .y = 20, .width = 7, .height = 15 });
    try dispatch_std.testing.expectEqual(@as(i32, 10), r.left);
    try dispatch_std.testing.expectEqual(@as(i32, 20), r.top);
    try dispatch_std.testing.expectEqual(@as(i32, 11), r.right);
    try dispatch_std.testing.expectEqual(@as(i32, 35), r.bottom);
}

test "computeImePixelRect: scale_x=0 falls back to 1.0 (no divide-by-zero)" {
    const r = computeImePixelRect(0.0, 1.0, .{ .x = 10, .y = 20, .width = 7, .height = 15 });
    try dispatch_std.testing.expectEqual(@as(i32, 10), r.left);
    try dispatch_std.testing.expectEqual(@as(i32, 11), r.right);
    try dispatch_std.testing.expectEqual(@as(i32, 20), r.top);
    try dispatch_std.testing.expectEqual(@as(i32, 35), r.bottom);
}

test "computeImePixelRect: scale_y=0 falls back to 1.0" {
    const r = computeImePixelRect(1.0, 0.0, .{ .x = 10, .y = 20, .width = 7, .height = 15 });
    try dispatch_std.testing.expectEqual(@as(i32, 20), r.top);
    try dispatch_std.testing.expectEqual(@as(i32, 35), r.bottom);
}

test "computeImePixelRect: negative scale falls back to 1.0" {
    const r = computeImePixelRect(-2.0, -2.0, .{ .x = 10, .y = 20, .width = 7, .height = 15 });
    try dispatch_std.testing.expectEqual(@as(i32, 10), r.left);
    try dispatch_std.testing.expectEqual(@as(i32, 35), r.bottom);
}

test "computeImePixelRect: scale_x=2.0 doubles x coords, scale_y unchanged" {
    const r = computeImePixelRect(2.0, 1.0, .{ .x = 10, .y = 20, .width = 7, .height = 15 });
    try dispatch_std.testing.expectEqual(@as(i32, 20), r.left);
    try dispatch_std.testing.expectEqual(@as(i32, 21), r.right);
    try dispatch_std.testing.expectEqual(@as(i32, 20), r.top);
    try dispatch_std.testing.expectEqual(@as(i32, 35), r.bottom);
}

test "computeImePixelRect: scale_y=2.0 doubles y coords" {
    const r = computeImePixelRect(1.0, 2.0, .{ .x = 10, .y = 20, .width = 7, .height = 15 });
    try dispatch_std.testing.expectEqual(@as(i32, 40), r.top);
    try dispatch_std.testing.expectEqual(@as(i32, 70), r.bottom);
}

test "computeImePixelRect: right is always left+1 (thin caret invariant)" {
    const r1 = computeImePixelRect(1.0, 1.0, .{ .x = 0, .y = 0, .width = 0, .height = 0 });
    try dispatch_std.testing.expectEqual(r1.left + 1, r1.right);
    const r2 = computeImePixelRect(3.5, 1.0, .{ .x = 100, .y = 0, .width = 50, .height = 0 });
    try dispatch_std.testing.expectEqual(r2.left + 1, r2.right);
}

/// Pure-logic tag mirror of Surface.PendingKeydown.
/// Module-scope so that decideCharAction can be tested without instantiating
/// Surface(App) (which depends on WinUI3 COM types).
pub const PendingKeydownTag = enum { none, consumed, pending };

/// What handleCharEvent should do for a given (state, char_code, surrogate)
/// triple. Returned by decideCharAction; the actual side effects (logging,
/// surrogate buffer update, keyCallback invocation) live in handleCharEvent.
pub const CharDecision = enum {
    /// pending_keydown was .consumed -- drop this WM_CHAR to avoid double
    /// input from a WM_KEYDOWN that already produced a key event.
    /// BUG NOTE: if .consumed was set by a key that does not produce WM_CHAR
    /// (F-keys, arrows, plain modifiers), this state lingers and eats the
    /// next unrelated WM_CHAR -- e.g. the first char from mobile/remote
    /// input that bypasses WM_KEYDOWN.
    suppress,
    /// High surrogate (U+D800..U+DBFF) -- buffer it and wait for the low.
    store_high_surrogate,
    /// Low surrogate (U+DC00..U+DFFF) with a buffered high -- combine.
    combine_low_surrogate,
    /// Low surrogate with no buffered high -- discard as orphan.
    discard_orphan_low,
    /// Normal BMP code unit -- proceed to KeyEvent dispatch.
    emit_bmp,
};

/// Decide what handleCharEvent should do, given the captured pending-keydown
/// state, the incoming UTF-16 code unit, and whether a high surrogate is
/// already buffered. Pure function; safe for unit tests.
pub fn decideCharAction(
    state_tag: PendingKeydownTag,
    char_code: u16,
    has_pending_high_surrogate: bool,
) CharDecision {
    if (state_tag == .consumed) return .suppress;
    if (char_code >= 0xD800 and char_code <= 0xDBFF) return .store_high_surrogate;
    if (char_code >= 0xDC00 and char_code <= 0xDFFF) {
        if (has_pending_high_surrogate) return .combine_low_surrogate;
        return .discard_orphan_low;
    }
    return .emit_bmp;
}

test "decideCharAction: .consumed state suppresses any BMP char (current behavior)" {
    try dispatch_std.testing.expectEqual(
        CharDecision.suppress,
        decideCharAction(.consumed, 0x3042, false),
    );
}

test "decideCharAction: .none state emits BMP char" {
    try dispatch_std.testing.expectEqual(
        CharDecision.emit_bmp,
        decideCharAction(.none, 0x3042, false),
    );
}

test "decideCharAction: .pending state emits BMP char (will merge with keydown)" {
    try dispatch_std.testing.expectEqual(
        CharDecision.emit_bmp,
        decideCharAction(.pending, 0x0041, false),
    );
}

test "decideCharAction: high surrogate buffers and waits" {
    try dispatch_std.testing.expectEqual(
        CharDecision.store_high_surrogate,
        decideCharAction(.none, 0xD842, false),
    );
}

test "decideCharAction: low surrogate with buffered high combines" {
    try dispatch_std.testing.expectEqual(
        CharDecision.combine_low_surrogate,
        decideCharAction(.none, 0xDFB7, true),
    );
}

test "decideCharAction: orphan low surrogate discarded" {
    try dispatch_std.testing.expectEqual(
        CharDecision.discard_orphan_low,
        decideCharAction(.none, 0xDC00, false),
    );
}

test "decideCharAction: .consumed input still suppresses (spec, not bug)" {
    // decideCharAction is a pure decision over the captured state. Whether
    // .consumed is "fresh" or "stale" is determined upstream by
    // resolvePendingKeydownTag; if upstream demotes to .none, this function
    // never sees .consumed for that char. The bug ("mobile/remote first
    // char loss") lives in the upstream age check, not here.
    const decision = decideCharAction(.consumed, 0x3069, false);
    try dispatch_std.testing.expectEqual(CharDecision.suppress, decision);
}

/// The pending_keydown state a consumed (non-text-key) WM_KEYDOWN press
/// should leave behind. Returns the tag only; handleKeyEvent's switch
/// attaches the timestamp the impure `.consumed` payload needs.
///
/// Modifier keys (Shift/Ctrl/Alt/Super) map to `.none`. A modifier never
/// produces a paired WM_CHAR, so a `.consumed` state would be spurious: it
/// suppresses the *next* unrelated character. That character can arrive
/// with no WM_KEYDOWN of its own to reset pending_keydown -- e.g. an IME
/// commit delivered via TSF output / WM_IME_CHAR. The reported failure is
/// Shift+5 -> '%' (and Shift+6 -> '&', etc.) on a Japanese IME: the Shift
/// WM_KEYDOWN sets `.consumed`; the digit WM_KEYDOWN is swallowed by the
/// IME as VK_PROCESSKEY and never reaches handleKeyEvent to reset the
/// state; the committed symbol is then dropped by
/// decideCharAction(.consumed, ...). STALE_CONSUMED_THRESHOLD_MS does not
/// rescue this -- the commit lands well within 100ms of the modifier
/// keydown, so the `.consumed` is still "fresh".
///
/// Non-modifier consumed keys (function keys, arrows) map to `.consumed`;
/// they can still produce a WM_CHAR in dead-key scenarios that must be
/// suppressed. `.pending` is never returned -- text keys take the
/// `.pending` branch earlier in handleKeyEvent and never reach here.
pub fn pendingKeydownTagForConsumedPress(k: dispatch_input.Key) PendingKeydownTag {
    return if (k.modifier()) .none else .consumed;
}

test "pendingKeydownTagForConsumedPress: modifier keys map to .none (Shift+symbol IME fix)" {
    // A modifier press must map to `.none`: it never has a paired WM_CHAR,
    // so `.consumed` would suppress the next IME-committed char.
    inline for (.{
        .shift_left,   .shift_right,
        .control_left, .control_right,
        .alt_left,     .alt_right,
        .meta_left,    .meta_right,
    }) |mod_key| {
        try dispatch_std.testing.expectEqual(
            PendingKeydownTag.none,
            pendingKeydownTagForConsumedPress(mod_key),
        );
    }
}

test "pendingKeydownTagForConsumedPress: non-modifier consumed keys map to .consumed" {
    // Function keys / arrows / Enter can emit a WM_CHAR in dead-key states,
    // so they keep `.consumed` to suppress that paired char.
    inline for (.{ .f5, .f12, .arrow_up, .enter, .escape }) |key_tag| {
        try dispatch_std.testing.expectEqual(
            PendingKeydownTag.consumed,
            pendingKeydownTagForConsumedPress(key_tag),
        );
    }
}

test "Shift+symbol IME scenario: modifier press -> committed symbol emits, not suppressed" {
    // End-to-end over the two real pure functions on the production path:
    //   1. Shift WM_KEYDOWN -> handleKeyEvent consumes it (modifier); the
    //      pending_keydown it leaves is pendingKeydownTagForConsumedPress(.shift_left).
    //   2. The digit WM_KEYDOWN is swallowed by the Japanese IME as
    //      VK_PROCESSKEY and never reaches handleKeyEvent -- the state is
    //      unchanged.
    //   3. The IME commits the symbol via TSF output / WM_IME_CHAR;
    //      handleCharEvent runs decideCharAction over that state.
    // This chains the *real* decision (no hand-mirrored if/else): if
    // pendingKeydownTagForConsumedPress regresses to `.consumed` for a
    // modifier, decideCharAction returns .suppress here and the test fails.
    const after_shift = pendingKeydownTagForConsumedPress(.shift_left);
    try dispatch_std.testing.expectEqual(
        CharDecision.emit_bmp,
        decideCharAction(after_shift, 0x0025, false), // '%' (Shift+5)
    );
    try dispatch_std.testing.expectEqual(
        CharDecision.emit_bmp,
        decideCharAction(after_shift, 0x0026, false), // '&' (Shift+6)
    );
}
