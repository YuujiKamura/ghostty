//! Dynamic read-only vector GUI slot support for WinUI 3 tabs (`SET_TAB_SLOT`).
//!
//! Architecture:
//! - Pure logic (protocol parsing, XAML pre-validation, 40% size clamping,
//!   and `(tab_id, edge)` coalescing queue) has zero COM/WinRT dependencies and
//!   is exhaustively unit-tested.
//! - UI-thread COM helpers (`SurfaceSlots`) wrap the existing `surface_grid`
//!   inside an `outer_grid` without modifying `xaml/Surface.xaml` or disturbing
//!   `surface_grid`'s pointer coordinate space or `SET_TAB_ACCENT` border.
const std = @import("std");
const Allocator = std.mem.Allocator;
const com = @import("com.zig");
const gen = @import("com_generated.zig");
const winrt = @import("winrt.zig");
const com_native = @import("com_native.zig");
const native_interop = @import("native_interop.zig");
const os = @import("os.zig");
const d3d = @import("surface_d3d.zig");
const util = @import("util.zig");

const log = std.log.scoped(.winui3_tab_slot);

/// Maximum allowed decoded XAML payload size (32 KiB).
pub const MAX_XAML_BYTES: usize = 32 * 1024;
/// Maximum allowed Base64 field length (32 KiB encodes to 43,692 bytes).
pub const MAX_B64_BYTES: usize = 45 * 1024;
/// Maximum fraction of the container dimension an XAML slot may occupy (40%).
pub const MAX_RATIO: f64 = 0.40;
/// Maximum fraction of the container dimension an image preview slot may occupy (55%).
pub const MAX_IMAGE_RATIO: f64 = 0.55;
/// Maximum allowed decoded single local image path length (bytes).
pub const MAX_IMAGE_PATH_BYTES: usize = 4096;
/// Maximum allowed total decoded multi-page image paths payload (bytes, up to 20 paths).
pub const MAX_IMAGE_PATHS_TOTAL_BYTES: usize = 24 * 1024;
/// Maximum allowed Base64-encoded image paths field length (bytes).
pub const MAX_IMAGE_PATH_B64_BYTES: usize = 34 * 1024;
/// Maximum number of images/pages stacked vertically in one `SET_TAB_IMAGE` slot.
pub const MAX_IMAGE_PAGES: usize = 20;
/// Maximum allowed decoded image caption length (bytes).
pub const MAX_IMAGE_CAPTION_BYTES: usize = 512;
/// Maximum allowed Base64-encoded image caption length (bytes).
pub const MAX_IMAGE_CAPTION_B64_BYTES: usize = 1024;
/// Maximum allowed decoded pinned tab label length (bytes).
pub const MAX_TAB_LABEL_BYTES: usize = 128;
/// Maximum allowed Base64-encoded pinned tab label length (bytes).
pub const MAX_TAB_LABEL_B64_BYTES: usize = 256;
/// Maximum allowed decoded web preview URL length (bytes, `SET_TAB_WEB`).
pub const MAX_WEB_URL_BYTES: usize = 4096;
/// Maximum allowed Base64-encoded web preview URL field length (bytes).
pub const MAX_WEB_URL_B64_BYTES: usize = 5464;
/// Maximum distinct `(tab_id, edge)` entries retained in the pending queue.
pub const MAX_PENDING_SLOTS: usize = 64;
/// Fallback container dimensions (DIP) when actual layout size is not yet known.
pub const FALLBACK_WIDTH_DIP: f64 = 800.0;
pub const FALLBACK_HEIGHT_DIP: f64 = 600.0;
/// Maximum fraction of the container a slot may occupy after the user drags
/// its splitter (85%), so the terminal never disappears completely.
pub const USER_MAX_RATIO: f64 = 0.85;
/// Smallest slot extent (DIP) the user can drag the splitter down to.
pub const MIN_USER_SLOT_DIP: f64 = 160.0;

/// Slot extent (DIP) after the user drags the splitter to `pointer_pos`, where
/// `pointer_pos` is measured from the left (right slot) or top (bottom slot)
/// of the outer grid whose width/height is `outer_extent`. The slot hugs the
/// far edge, so its extent is the distance from the pointer to that edge,
/// clamped to [MIN_USER_SLOT_DIP, USER_MAX_RATIO * outer_extent]. Returns null
/// while the outer grid has no usable size yet.
pub fn computeUserSlotExtent(outer_extent: f64, pointer_pos: f64) ?f64 {
    if (!std.math.isFinite(outer_extent) or outer_extent <= 0.0) return null;
    if (!std.math.isFinite(pointer_pos)) return null;
    const max_extent = @floor(outer_extent * USER_MAX_RATIO);
    const min_extent = @min(MIN_USER_SLOT_DIP, max_extent);
    const raw = outer_extent - pointer_pos;
    return @floor(@min(@max(raw, min_extent), max_extent));
}

pub const Edge = enum(u8) {
    right = 0,
    bottom = 1,

    pub fn parse(raw: []const u8) ?Edge {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(s, "right")) return .right;
        if (std.ascii.eqlIgnoreCase(s, "bottom")) return .bottom;
        return null;
    }

    pub fn name(self: Edge) []const u8 {
        return switch (self) {
            .right => "right",
            .bottom => "bottom",
        };
    }
};

pub const SizeSpec = union(enum) {
    auto,
    px: u32,

    pub fn parse(raw: []const u8) ?SizeSpec {
        const s = std.mem.trim(u8, raw, " \t\r\n");
        if (s.len == 0) return null;
        if (std.ascii.eqlIgnoreCase(s, "auto")) return .auto;
        const val = std.fmt.parseInt(u32, s, 10) catch return null;
        return .{ .px = val };
    }
};

pub const ClampedTrack = struct {
    grid_unit_type: i32,
    value: f64,
    max_dip: f64,
};

/// Compute Grid track length and MaxWidth/MaxHeight bounded to at most 40%
/// of the container dimension (default for `SET_TAB_SLOT`).
pub fn computeTrack(spec: SizeSpec, container_dip: f64, fallback_dip: f64) ClampedTrack {
    return computeTrackWithRatio(spec, container_dip, fallback_dip, MAX_RATIO);
}

/// Compute Grid track length and MaxWidth/MaxHeight bounded to `max_ratio`
/// (e.g. `MAX_RATIO` 40% for XAML slots, `MAX_IMAGE_RATIO` 55% for image previews).
pub fn computeTrackWithRatio(spec: SizeSpec, container_dip: f64, fallback_dip: f64, max_ratio: f64) ClampedTrack {
    const valid_container = if (std.math.isFinite(container_dip) and container_dip > 0.0)
        container_dip
    else
        fallback_dip;
    const clamped_ratio = @min(@max(max_ratio, 0.05), 0.90);
    const max_dip = @max(1.0, @floor(valid_container * clamped_ratio));
    return switch (spec) {
        .auto => .{
            .grid_unit_type = com.GridUnitType.Auto,
            .value = 1.0,
            .max_dip = max_dip,
        },
        .px => |requested| blk: {
            if (requested == 0) {
                break :blk .{
                    .grid_unit_type = com.GridUnitType.Pixel,
                    .value = 0.0,
                    .max_dip = 0.0,
                };
            }
            const clamped = @min(@as(f64, @floatFromInt(requested)), max_dip);
            break :blk .{
                .grid_unit_type = com.GridUnitType.Pixel,
                .value = clamped,
                .max_dip = max_dip,
            };
        },
    };
}

pub const ValidationError = error{
    EmptyXaml,
    TooLarge,
    InvalidUtf8,
    NullByte,
    MalformedMarkup,
    DoctypeForbidden,
    XClassForbidden,
    EventAttributeForbidden,
    UriSchemeForbidden,
    ForbiddenElement,
};

/// Pre-validate external XAML before handing it to `XamlReader.Load`.
///
/// Rejects:
/// - Empty or >32 KiB payloads, NUL bytes, invalid UTF-8
/// - `<!DOCTYPE` / `<!ENTITY` declarations
/// - `x:Class` attributes
/// - Code-behind event handler attributes (`Click=`, `Tapped=`, `Loaded=`, etc.)
/// - External/local URI schemes (`http:`, `https:`, `file:`, `ftp:`,
///   `ms-appx:`, `ms-appdata:`, `ms-resource:`, `javascript:`, `data:`)
///   outside standard Microsoft XAML `xmlns` declarations
/// - Heavy/active host elements (`WebView`, `WebView2`, `MediaPlayerElement`, `MediaElement`)
pub fn validateXaml(xaml: []const u8) ValidationError!void {
    if (xaml.len == 0) return error.EmptyXaml;
    if (xaml.len > MAX_XAML_BYTES) return error.TooLarge;
    if (std.mem.indexOfScalar(u8, xaml, 0) != null) return error.NullByte;
    if (!std.unicode.utf8ValidateSlice(xaml)) return error.InvalidUtf8;

    const trimmed = std.mem.trim(u8, xaml, " \t\r\n");
    if (trimmed.len < 3 or trimmed[0] != '<' or trimmed[trimmed.len - 1] != '>') {
        return error.MalformedMarkup;
    }

    var i: usize = 0;
    while (i < trimmed.len) {
        const lt = std.mem.indexOfScalarPos(u8, trimmed, i, '<') orelse break;
        if (lt + 1 >= trimmed.len) return error.MalformedMarkup;

        // Comment: <!-- ... -->
        if (std.mem.startsWith(u8, trimmed[lt..], "<!--")) {
            const end_comment = std.mem.indexOfPos(u8, trimmed, lt + 4, "-->") orelse return error.MalformedMarkup;
            i = end_comment + 3;
            continue;
        }
        // CDATA: <![CDATA[ ... ]]>
        if (std.mem.startsWith(u8, trimmed[lt..], "<![CDATA[")) {
            const end_cdata = std.mem.indexOfPos(u8, trimmed, lt + 9, "]]>") orelse return error.MalformedMarkup;
            if (containsForbiddenUriScheme(trimmed[lt + 9 .. end_cdata])) return error.UriSchemeForbidden;
            i = end_cdata + 3;
            continue;
        }
        // Processing instruction <? ... ?>
        if (trimmed[lt + 1] == '?') {
            const end_pi = std.mem.indexOfPos(u8, trimmed, lt + 2, "?>") orelse return error.MalformedMarkup;
            i = end_pi + 2;
            continue;
        }
        // Markup declaration <!DOCTYPE / <!ENTITY / etc.
        if (trimmed[lt + 1] == '!') {
            return error.DoctypeForbidden;
        }
        // Closing tag </...>
        if (trimmed[lt + 1] == '/') {
            const gt = std.mem.indexOfScalarPos(u8, trimmed, lt + 2, '>') orelse return error.MalformedMarkup;
            i = gt + 1;
            continue;
        }

        // Opening or self-closing tag: parse element name.
        var pos = lt + 1;
        const name_start = pos;
        while (pos < trimmed.len and isXmlNameChar(trimmed[pos])) : (pos += 1) {}
        if (pos == name_start) return error.MalformedMarkup;
        const elem_name = trimmed[name_start..pos];
        if (isForbiddenElement(elem_name)) return error.ForbiddenElement;

        // Scan attributes until '>'.
        while (pos < trimmed.len) {
            while (pos < trimmed.len and isAsciiSpace(trimmed[pos])) : (pos += 1) {}
            if (pos >= trimmed.len) return error.MalformedMarkup;
            if (trimmed[pos] == '>') {
                pos += 1;
                break;
            }
            if (trimmed[pos] == '/' and pos + 1 < trimmed.len and trimmed[pos + 1] == '>') {
                pos += 2;
                break;
            }

            const attr_start = pos;
            while (pos < trimmed.len and isXmlNameChar(trimmed[pos])) : (pos += 1) {}
            if (pos == attr_start) return error.MalformedMarkup;
            const attr_name = trimmed[attr_start..pos];

            if (isXClassAttr(attr_name)) return error.XClassForbidden;
            if (isForbiddenEventAttr(attr_name)) return error.EventAttributeForbidden;

            while (pos < trimmed.len and isAsciiSpace(trimmed[pos])) : (pos += 1) {}
            if (pos >= trimmed.len or trimmed[pos] != '=') return error.MalformedMarkup;
            pos += 1;
            while (pos < trimmed.len and isAsciiSpace(trimmed[pos])) : (pos += 1) {}
            if (pos >= trimmed.len) return error.MalformedMarkup;

            const quote = trimmed[pos];
            if (quote != '"' and quote != '\'') return error.MalformedMarkup;
            pos += 1;
            const val_start = pos;
            const val_end = std.mem.indexOfScalarPos(u8, trimmed, val_start, quote) orelse return error.MalformedMarkup;
            const attr_val = trimmed[val_start..val_end];
            pos = val_end + 1;

            if (isXmlnsAttr(attr_name)) {
                if (!isAllowedXmlnsValue(attr_val)) return error.UriSchemeForbidden;
            } else {
                if (containsForbiddenUriScheme(attr_val)) return error.UriSchemeForbidden;
            }
        }
        i = pos;
    }
}

fn isAsciiSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isXmlNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == ':' or c == '.';
}

fn localName(name: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, name, ':')) |colon| {
        return name[colon + 1 ..];
    }
    return name;
}

fn isXClassAttr(attr_name: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(attr_name, "x:Class")) return true;
    // Also reject any namespace-prefixed `:Class` (e.g. `foo:Class`).
    if (std.mem.indexOfScalar(u8, attr_name, ':')) |colon| {
        return std.ascii.eqlIgnoreCase(attr_name[colon + 1 ..], "Class");
    }
    return false;
}

fn isXmlnsAttr(attr_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(attr_name, "xmlns") or
        (attr_name.len > 6 and std.ascii.eqlIgnoreCase(attr_name[0..6], "xmlns:"));
}

fn isAllowedXmlnsValue(val: []const u8) bool {
    const s = std.mem.trim(u8, val, " \t\r\n");
    const allowed_exact = [_][]const u8{
        "http://schemas.microsoft.com/winfx/2006/xaml/presentation",
        "http://schemas.microsoft.com/winfx/2006/xaml",
        "http://schemas.openxmlformats.org/markup-compatibility/2006",
    };
    for (allowed_exact) |ok| {
        if (std.ascii.eqlIgnoreCase(s, ok)) return true;
    }
    if (s.len > 6 and std.ascii.eqlIgnoreCase(s[0..6], "using:")) {
        const ns = s[6..];
        if (std.ascii.startsWithIgnoreCase(ns, "Microsoft.UI.Xaml")) return true;
    }
    return false;
}

fn isForbiddenElement(elem_name: []const u8) bool {
    const local = localName(elem_name);
    const forbidden = [_][]const u8{
        "WebView",
        "WebView2",
        "MediaPlayerElement",
        "MediaElement",
        "Frame",
    };
    for (forbidden) |f| {
        if (std.ascii.eqlIgnoreCase(local, f)) return true;
    }
    return false;
}

fn isForbiddenEventAttr(attr_name: []const u8) bool {
    // Attached events like UIElement.Tapped or PointerPressed also end with the event name.
    const leaf = if (std.mem.lastIndexOfScalar(u8, attr_name, '.')) |dot|
        attr_name[dot + 1 ..]
    else
        localName(attr_name);

    const events = [_][]const u8{
        "Click",
        "Tapped",
        "DoubleTapped",
        "RightTapped",
        "Holding",
        "Loaded",
        "Unloaded",
        "Loading",
        "SizeChanged",
        "LayoutUpdated",
        "PointerPressed",
        "PointerMoved",
        "PointerReleased",
        "PointerEntered",
        "PointerExited",
        "PointerWheelChanged",
        "PointerCaptureLost",
        "PointerCanceled",
        "KeyDown",
        "KeyUp",
        "PreviewKeyDown",
        "PreviewKeyUp",
        "CharacterReceived",
        "GotFocus",
        "LostFocus",
        "GettingFocus",
        "LosingFocus",
        "TextChanged",
        "SelectionChanged",
        "ValueChanged",
        "Checked",
        "Unchecked",
        "Indeterminate",
        "Toggled",
        "DragStarting",
        "DropCompleted",
        "DragEnter",
        "DragLeave",
        "DragOver",
        "Drop",
        "ImageOpened",
        "ImageFailed",
        "MediaFailed",
        "MediaOpened",
        "NavigationStarting",
        "NavigationCompleted",
        "ContextRequested",
        "ContextCanceled",
        "Scroll",
        "Opened",
        "Closed",
        "Opening",
        "Closing",
        "Invoked",
        "ManipulationStarted",
        "ManipulationDelta",
        "ManipulationCompleted",
    };
    for (events) |ev| {
        if (std.ascii.eqlIgnoreCase(leaf, ev)) return true;
    }
    return false;
}

fn containsForbiddenUriScheme(value: []const u8) bool {
    // Reject entity-encoded colons/schemes as well? Checking raw + decoded common schemes.
    const schemes = [_][]const u8{
        "http:",
        "https:",
        "file:",
        "ftp:",
        "ms-appx:",
        "ms-appdata:",
        "ms-resource:",
        "javascript:",
        "data:",
    };
    // Strip ASCII whitespace / control chars into a small sliding match so "ht\ntp:" cannot bypass.
    var idx: usize = 0;
    while (idx < value.len) : (idx += 1) {
        if (!std.ascii.isAlphabetic(value[idx])) continue;
        for (schemes) |scheme| {
            if (matchesIgnoringControlAndSpace(value[idx..], scheme)) return true;
        }
    }
    return false;
}

fn matchesIgnoringControlAndSpace(haystack: []const u8, needle: []const u8) bool {
    var h: usize = 0;
    var n: usize = 0;
    while (n < needle.len) {
        while (h < haystack.len and haystack[h] <= 0x20) : (h += 1) {}
        if (h >= haystack.len) return false;
        if (std.ascii.toLower(haystack[h]) != std.ascii.toLower(needle[n])) return false;
        h += 1;
        n += 1;
    }
    return true;
}

pub const ParseError = error{
    InvalidUsage,
    InvalidEdge,
    InvalidSize,
    PayloadTooLarge,
    InvalidBase64,
    OutOfMemory,
} || ValidationError;

pub const ParsedRequest = struct {
    tab_selector: []const u8,
    edge: Edge,
    size: SizeSpec,
    /// Owned decoded UTF-8 XAML bytes, or `null` when clearing the slot.
    xaml_utf8: ?[]u8,

    pub fn deinit(self: *ParsedRequest, allocator: Allocator) void {
        if (self.xaml_utf8) |x| allocator.free(x);
        self.xaml_utf8 = null;
    }
};

/// Parse `SET_TAB_SLOT|<tab>|<edge>|<size>|<b64_xaml|clear>`.
pub fn parseRequest(allocator: Allocator, req: []const u8) ParseError!ParsedRequest {
    var it = std.mem.splitScalar(u8, req, '|');
    const cmd = it.next() orelse return error.InvalidUsage;
    if (!std.mem.eql(u8, cmd, "SET_TAB_SLOT")) return error.InvalidUsage;

    const tab_sel = std.mem.trim(u8, it.next() orelse return error.InvalidUsage, " \t\r\n");
    if (tab_sel.len == 0) return error.InvalidUsage;

    const edge_str = it.next() orelse return error.InvalidUsage;
    const edge = Edge.parse(edge_str) orelse return error.InvalidEdge;

    const size_str = it.next() orelse return error.InvalidUsage;
    const size = SizeSpec.parse(size_str) orelse return error.InvalidSize;

    const payload_raw = std.mem.trim(u8, it.next() orelse return error.InvalidUsage, " \t\r\n");
    // Reject unexpected extra `|` segments so malformed requests fail fast.
    if (it.next() != null) return error.InvalidUsage;

    const is_clear = payload_raw.len == 0 or
        std.ascii.eqlIgnoreCase(payload_raw, "clear") or
        std.ascii.eqlIgnoreCase(payload_raw, "none") or
        (size == .px and size.px == 0);
    if (is_clear) {
        return .{
            .tab_selector = tab_sel,
            .edge = edge,
            .size = .{ .px = 0 },
            .xaml_utf8 = null,
        };
    }

    if (payload_raw.len > MAX_B64_BYTES) return error.PayloadTooLarge;

    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(payload_raw) catch return error.InvalidBase64;
    if (decoded_len == 0) return error.EmptyXaml;
    if (decoded_len > MAX_XAML_BYTES) return error.TooLarge;

    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);
    decoder.decode(decoded, payload_raw) catch return error.InvalidBase64;

    try validateXaml(decoded);

    return .{
        .tab_selector = tab_sel,
        .edge = edge,
        .size = size,
        .xaml_utf8 = decoded,
    };
}

pub const ImagePayload = struct {
    /// One or more validated local image paths (1..MAX_IMAGE_PAGES), rendered top-to-bottom.
    paths_utf8: [][]u8,
    pdf_utf8: ?[]u8 = null,
    caption_utf8: ?[]u8 = null,

    pub fn deinit(self: *ImagePayload, allocator: Allocator) void {
        for (self.paths_utf8) |p| allocator.free(p);
        allocator.free(self.paths_utf8);
        if (self.pdf_utf8) |pdf| allocator.free(pdf);
        if (self.caption_utf8) |c| allocator.free(c);
        self.* = undefined;
    }
};

pub const WebPayload = struct {
    /// Validated `http://` or `https://` URL (see `validateWebUrl`).
    url_utf8: []u8,
    caption_utf8: ?[]u8 = null,

    pub fn deinit(self: *WebPayload, allocator: Allocator) void {
        allocator.free(self.url_utf8);
        if (self.caption_utf8) |c| allocator.free(c);
        self.* = undefined;
    }
};

pub const SurfacePayload = struct {
    /// Borrowed DXGI shared texture handle. The producer keeps the texture
    /// alive until the UI thread has opened and copied it.
    handle: ?os.HANDLE,
    /// Source process ID and destination for surface events.
    pid: u32,
    caption_utf8: ?[]u8 = null,

    pub fn deinit(self: *SurfacePayload, allocator: Allocator) void {
        self.handle = null;
        if (self.caption_utf8) |c| allocator.free(c);
        self.* = undefined;
    }
};

pub const Payload = union(enum) {
    clear,
    xaml: []u8,
    image: ImagePayload,
    web: WebPayload,
    surface: SurfacePayload,

    pub fn deinit(self: *Payload, allocator: Allocator) void {
        switch (self.*) {
            .clear => {},
            .xaml => |buf| allocator.free(buf),
            .image => |*img| img.deinit(allocator),
            .web => |*w| w.deinit(allocator),
            .surface => |*s| s.deinit(allocator),
        }
        self.* = .clear;
    }

    pub fn maxRatio(self: Payload) f64 {
        return switch (self) {
            .image, .web, .surface => MAX_IMAGE_RATIO,
            .xaml, .clear => MAX_RATIO,
        };
    }

    pub fn kindName(self: Payload) []const u8 {
        return switch (self) {
            .clear => "clear",
            .xaml => "xaml",
            .image => "image",
            .web => "web",
            .surface => "surface",
        };
    }
};

pub const ImageValidationError = error{
    EmptyImagePath,
    ImagePathTooLarge,
    TooManyImagePages,
    InvalidUtf8,
    NullByte,
    ControlCharForbidden,
    ImagePathNotLocal,
    ImageTraversalForbidden,
    UnsupportedImageExtension,
    ImageNotFound,
    ImageNotAFile,
    CaptionTooLarge,
};

pub const ParseImageError = ImageValidationError || error{
    InvalidImageUsage,
    InvalidEdge,
    InvalidSize,
    InvalidBase64,
    OutOfMemory,
};

pub const ParsedImageRequest = struct {
    tab_selector: []const u8,
    edge: Edge,
    size: SizeSpec,
    /// `null` when clearing the slot (`clear` or `size == 0`).
    image: ?ImagePayload,

    pub fn deinit(self: *ParsedImageRequest, allocator: Allocator) void {
        if (self.image) |*img| {
            img.deinit(allocator);
            self.image = null;
        }
    }
};

const allowed_image_extensions = [_][]const u8{
    ".png",
    ".jpg",
    ".jpeg",
    ".bmp",
    ".webp",
};

/// Pure syntax validation for local image paths used by `SET_TAB_IMAGE`.
///
/// Strictly requires a Windows local drive-letter absolute path (`C:\...` or `C:/...`)
/// ending in `.png`, `.jpg`, `.jpeg`, `.bmp`, or `.webp` (case-insensitive).
/// Rejects `http:`, `https:`, `file:`, UNC paths (`\\server\...`, `//server/...`,
/// `\\?\...`), relative paths, `..` traversal components, control characters, and
/// non-image extensions.
pub fn validateImagePath(path_utf8: []const u8) ImageValidationError!void {
    if (path_utf8.len == 0) return error.EmptyImagePath;
    if (path_utf8.len > MAX_IMAGE_PATH_BYTES) return error.ImagePathTooLarge;
    if (std.mem.indexOfScalar(u8, path_utf8, 0) != null) return error.NullByte;
    if (!std.unicode.utf8ValidateSlice(path_utf8)) return error.InvalidUtf8;

    for (path_utf8) |c| {
        if (c < 0x20 or c == 0x7F) return error.ControlCharForbidden;
    }

    // Must be a local Windows drive-letter absolute path: `X:\...` or `X:/...`.
    // This rejects URIs (`http://`, `https://`, `file:///`, `ms-appx://`),
    // UNC paths (`\\server\share`, `//server/share`, `\\?\UNC\...`), and relative paths.
    if (path_utf8.len < 4) return error.ImagePathNotLocal;
    if (!std.ascii.isAlphabetic(path_utf8[0]) or path_utf8[1] != ':') {
        return error.ImagePathNotLocal;
    }
    if (path_utf8[2] != '\\' and path_utf8[2] != '/') {
        return error.ImagePathNotLocal;
    }
    // Reject additional colons after the drive letter (blocks ADS `file.png:stream`
    // and embedded URI schemes).
    if (std.mem.indexOfScalarPos(u8, path_utf8, 2, ':') != null) {
        return error.ImagePathNotLocal;
    }

    // Reject `..` path traversal components and grab the final path segment.
    var seg_start: usize = 3;
    var last_seg: []const u8 = "";
    var i: usize = 3;
    while (i <= path_utf8.len) : (i += 1) {
        const at_sep = (i == path_utf8.len) or path_utf8[i] == '\\' or path_utf8[i] == '/';
        if (!at_sep) continue;
        const seg = path_utf8[seg_start..i];
        if (std.mem.eql(u8, seg, "..")) return error.ImageTraversalForbidden;
        if (seg.len > 0) last_seg = seg;
        seg_start = i + 1;
    }
    if (last_seg.len == 0 or path_utf8[path_utf8.len - 1] == '\\' or path_utf8[path_utf8.len - 1] == '/') {
        return error.UnsupportedImageExtension;
    }

    const dot_idx = std.mem.lastIndexOfScalar(u8, last_seg, '.') orelse return error.UnsupportedImageExtension;
    const ext = last_seg[dot_idx..];
    for (allowed_image_extensions) |allowed| {
        if (std.ascii.eqlIgnoreCase(ext, allowed)) return;
    }
    return error.UnsupportedImageExtension;
}

/// Verify on disk that the validated local image path exists and is a regular file.
pub fn checkLocalImageFileExists(path_utf8: []const u8) ImageValidationError!void {
    try validateImagePath(path_utf8);
    const file = std.fs.openFileAbsolute(path_utf8, .{}) catch |err| switch (err) {
        error.IsDir => return error.ImageNotAFile,
        else => return error.ImageNotFound,
    };
    defer file.close();
    const stat = file.stat() catch return error.ImageNotFound;
    if (stat.kind != .file) return error.ImageNotAFile;
}

/// Verify on disk that every validated local image path exists and is a regular file.
pub fn checkLocalImageFilesExist(paths: []const []u8) ImageValidationError!void {
    if (paths.len == 0) return error.EmptyImagePath;
    if (paths.len > MAX_IMAGE_PAGES) return error.TooManyImagePages;
    for (paths) |path_utf8| {
        try checkLocalImageFileExists(path_utf8);
    }
}

/// Parse `SET_TAB_IMAGE|<tab>|<edge>|<size>|<paths_b64|clear>[|<caption_b64>]`.
/// `<paths_b64>` decodes to either a single local image path or `\n`-separated
/// local image paths (up to `MAX_IMAGE_PAGES` = 20). Every line undergoes the
/// same strict local-path and extension validation.
pub fn parseImageRequest(allocator: Allocator, req: []const u8) ParseImageError!ParsedImageRequest {
    var it = std.mem.splitScalar(u8, req, '|');
    const cmd = it.next() orelse return error.InvalidImageUsage;
    if (!std.mem.eql(u8, cmd, "SET_TAB_IMAGE")) return error.InvalidImageUsage;

    const tab_sel = std.mem.trim(u8, it.next() orelse return error.InvalidImageUsage, " \t\r\n");
    if (tab_sel.len == 0) return error.InvalidImageUsage;

    const edge_raw = it.next() orelse return error.InvalidImageUsage;
    const size_raw = it.next() orelse return error.InvalidImageUsage;
    const path_raw = std.mem.trim(u8, it.next() orelse return error.InvalidImageUsage, " \t\r\n");
    const caption_raw_opt = it.next();
    const pdf_raw_opt = it.next();
    if (it.next() != null) return error.InvalidImageUsage;

    const edge = Edge.parse(edge_raw) orelse return error.InvalidEdge;
    const size = SizeSpec.parse(size_raw) orelse return error.InvalidSize;

    if (std.ascii.eqlIgnoreCase(path_raw, "clear") or
        (size == .px and size.px == 0))
    {
        return .{
            .tab_selector = tab_sel,
            .edge = edge,
            .size = .{ .px = 0 },
            .image = null,
        };
    }

    if (path_raw.len == 0) return error.EmptyImagePath;
    if (path_raw.len > MAX_IMAGE_PATH_B64_BYTES) return error.ImagePathTooLarge;

    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(path_raw) catch return error.InvalidBase64;
    if (decoded_len == 0) return error.EmptyImagePath;
    if (decoded_len > MAX_IMAGE_PATHS_TOTAL_BYTES) return error.ImagePathTooLarge;

    const decoded_raw = try allocator.alloc(u8, decoded_len);
    defer allocator.free(decoded_raw);
    decoder.decode(decoded_raw, path_raw) catch return error.InvalidBase64;

    if (std.mem.indexOfScalar(u8, decoded_raw, 0) != null) return error.NullByte;
    if (!std.unicode.utf8ValidateSlice(decoded_raw)) return error.InvalidUtf8;

    const trimmed_block = std.mem.trimRight(u8, decoded_raw, "\r\n");
    if (trimmed_block.len == 0) return error.EmptyImagePath;

    var paths_list = std.ArrayListUnmanaged([]u8){};
    errdefer {
        for (paths_list.items) |p| allocator.free(p);
        paths_list.deinit(allocator);
    }

    var line_it = std.mem.splitScalar(u8, trimmed_block, '\n');
    while (line_it.next()) |raw_line| {
        const line = std.mem.trimRight(u8, raw_line, "\r");
        if (paths_list.items.len >= MAX_IMAGE_PAGES) return error.TooManyImagePages;
        try validateImagePath(line);
        try paths_list.append(allocator, try allocator.dupe(u8, line));
    }
    if (paths_list.items.len == 0) return error.EmptyImagePath;
    const owned_paths = try paths_list.toOwnedSlice(allocator);
    errdefer {
        for (owned_paths) |p| allocator.free(p);
        allocator.free(owned_paths);
    }

    var caption_opt: ?[]u8 = null;
    errdefer if (caption_opt) |c| allocator.free(c);
    if (caption_raw_opt) |cap_raw_untrimmed| {
        const cap_raw = std.mem.trim(u8, cap_raw_untrimmed, " \t\r\n");
        if (cap_raw.len > 0) {
            if (cap_raw.len > MAX_IMAGE_CAPTION_B64_BYTES) return error.CaptionTooLarge;
            const cap_len = decoder.calcSizeForSlice(cap_raw) catch return error.InvalidBase64;
            if (cap_len > MAX_IMAGE_CAPTION_BYTES) return error.CaptionTooLarge;
            if (cap_len > 0) {
                const cap_buf = try allocator.alloc(u8, cap_len);
                errdefer allocator.free(cap_buf);
                decoder.decode(cap_buf, cap_raw) catch return error.InvalidBase64;
                if (std.mem.indexOfScalar(u8, cap_buf, 0) != null) return error.NullByte;
                if (!std.unicode.utf8ValidateSlice(cap_buf)) return error.InvalidUtf8;
                for (cap_buf) |c| {
                    if (c < 0x20 and c != '\t') return error.ControlCharForbidden;
                }
                caption_opt = cap_buf;
            }
        }
    }

    errdefer if (caption_opt) |caption| allocator.free(caption);
    const pdf = if (pdf_raw_opt) |encoded| blk: {
        const len = decoder.calcSizeForSlice(encoded) catch return error.InvalidBase64;
        if (len < 7 or len > MAX_IMAGE_PATH_BYTES) return error.InvalidImageUsage;
        const path = try allocator.alloc(u8, len);
        errdefer allocator.free(path);
        decoder.decode(path, encoded) catch return error.InvalidBase64;
        if (!std.ascii.eqlIgnoreCase(path[len - 4 ..], ".pdf")) return error.InvalidImageUsage;
        @memcpy(path[len - 4 ..], ".png");
        try validateImagePath(path);
        @memcpy(path[len - 4 ..], ".pdf");
        break :blk path;
    } else null;
    return .{
        .tab_selector = tab_sel,
        .edge = edge,
        .size = size,
        .image = .{
            .pdf_utf8 = pdf,
            .paths_utf8 = owned_paths,
            .caption_utf8 = caption_opt,
        },
    };
}

/// Convert a validated local Windows path (`C:\dir\日本語 file.png`) into a
/// percent-encoded `file:///C:/dir/%E6%97%A5...%20file.png` URI for `Windows.Foundation.Uri`.
pub fn localPathToFileUri(allocator: Allocator, path_utf8: []const u8) ![]u8 {
    var out = std.ArrayListUnmanaged(u8){};
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "file:///");
    // Preserve drive letter and colon (`C:`).
    if (path_utf8.len >= 2 and std.ascii.isAlphabetic(path_utf8[0]) and path_utf8[1] == ':') {
        try out.append(allocator, path_utf8[0]);
        try out.append(allocator, ':');
    }
    const rest = if (path_utf8.len >= 2 and path_utf8[1] == ':') path_utf8[2..] else path_utf8;
    const hex = "0123456789ABCDEF";
    for (rest) |b| {
        if (b == '\\' or b == '/') {
            try out.append(allocator, '/');
        } else if (std.ascii.isAlphanumeric(b) or b == '-' or b == '.' or b == '_' or b == '~') {
            try out.append(allocator, b);
        } else {
            try out.append(allocator, '%');
            try out.append(allocator, hex[(b >> 4) & 0x0F]);
            try out.append(allocator, hex[b & 0x0F]);
        }
    }
    return try out.toOwnedSlice(allocator);
}

fn appendXmlEscaped(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&apos;"),
            else => try out.append(allocator, c),
        }
    }
}

/// Horizontal chrome subtracted from the slot width so the inner `StackPanel`
/// fits cleanly at 1.0x zoom without triggering a horizontal scrollbar:
/// outer padding (20) + outer border (1) + scrollviewer right padding (4) +
/// subtle scrollbar clearance (11) = 36 DIP.
pub const IMAGE_CONTENT_INSET_DIP: f64 = 36.0;

/// Compute the base width (DIP) for the `StackPanel` inside the zoomable
/// `ScrollViewer` so 1.0x zoom fits the slot cleanly and 1.0x–4.0x zoom scales
/// smoothly without collapsing or expanding to infinite width.
pub fn computeImageContentWidthDip(edge: Edge, size: SizeSpec, avail_w_dip: f64) f64 {
    return computeImageContentWidthDipWithRatio(edge, size, avail_w_dip, MAX_IMAGE_RATIO);
}

/// Same as `computeImageContentWidthDip` but with an explicit width cap, used
/// once the user has dragged the splitter past the default 55% image cap.
pub fn computeImageContentWidthDipWithRatio(edge: Edge, size: SizeSpec, avail_w_dip: f64, max_ratio: f64) f64 {
    const valid_w = if (std.math.isFinite(avail_w_dip) and avail_w_dip > 0.0)
        avail_w_dip
    else
        FALLBACK_WIDTH_DIP;
    const slot_w: f64 = switch (edge) {
        .right => blk: {
            const track = computeTrackWithRatio(size, valid_w, FALLBACK_WIDTH_DIP, max_ratio);
            break :blk switch (size) {
                .auto => track.max_dip,
                .px => track.value,
            };
        },
        .bottom => valid_w,
    };
    return @max(120.0, @floor(slot_w - IMAGE_CONTENT_INSET_DIP));
}

/// Build the trusted internal dark-frame XAML host containing a native WinUI 3
/// `ScrollViewer` (`ZoomMode="Enabled"`, `MinZoomFactor="1.0"`, `MaxZoomFactor="4.0"`,
/// `HorizontalScrollMode="Auto"`, `HorizontalScrollBarVisibility="Auto"`,
/// `VerticalScrollMode="Auto"`, `VerticalScrollBarVisibility="Auto"`) wrapping a
/// vertical `StackPanel` (`x:Name="SlotImageStack"`, `Spacing="8"`, `Width="{content_width_dip}"`)
/// of `<Image x:Name="SlotPreviewImage{i}" Stretch="Uniform"/>` cards, plus an
/// optional XML-escaped caption header and per-page `i / N` labels when `page_count > 1`.
/// Never embeds untrusted URIs or attributes in XAML; image sources are attached
/// separately via `BitmapImage` + `IImage.SetSource`.
pub fn buildImageFrameXaml(
    allocator: Allocator,
    edge: Edge,
    page_count: usize,
    content_width_dip: f64,
    caption_utf8: ?[]const u8,
) ![]u8 {
    const count = @max(@as(usize, 1), @min(page_count, MAX_IMAGE_PAGES));
    const width_px: u32 = @intFromFloat(@max(120.0, @floor(if (std.math.isFinite(content_width_dip)) content_width_dip else 360.0)));
    var out = std.ArrayListUnmanaged(u8){};
    errdefer out.deinit(allocator);

    const border_thickness = switch (edge) {
        .right => "1,0,0,0",
        .bottom => "0,1,0,0",
    };

    try out.appendSlice(
        allocator,
        "<Border xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" " ++
            "xmlns:x=\"http://schemas.microsoft.com/winfx/2006/xaml\" " ++
            "Background=\"#11141C\" BorderBrush=\"#2A3142\" BorderThickness=\"",
    );
    try out.appendSlice(allocator, border_thickness);
    try out.appendSlice(allocator, "\" Padding=\"10\">");

    const has_caption = if (caption_utf8) |c| std.mem.trim(u8, c, " \t").len > 0 else false;
    if (has_caption) {
        try out.appendSlice(
            allocator,
            "<Grid RowSpacing=\"8\">" ++
                "<Grid.RowDefinitions><RowDefinition Height=\"Auto\"/><RowDefinition Height=\"*\"/></Grid.RowDefinitions>" ++
                "<Border Grid.Row=\"0\" Background=\"#181D2B\" BorderBrush=\"#2A3347\" BorderThickness=\"1\" CornerRadius=\"6\" Padding=\"10,6,36,6\">" ++
                "<TextBlock FontSize=\"12\" FontWeight=\"SemiBold\" Foreground=\"#E2E8F0\" TextTrimming=\"CharacterEllipsis\" Text=\"",
        );
        try appendXmlEscaped(allocator, &out, std.mem.trim(u8, caption_utf8.?, " \t"));
        try out.appendSlice(allocator, "\"/></Border>");
    }

    try out.appendSlice(allocator, if (has_caption)
        "<ScrollViewer Grid.Row=\"1\" VerticalScrollBarVisibility=\"Auto\" HorizontalScrollBarVisibility=\"Auto\" " ++
            "VerticalScrollMode=\"Auto\" HorizontalScrollMode=\"Auto\" " ++
            "ZoomMode=\"Enabled\" MinZoomFactor=\"1.0\" MaxZoomFactor=\"4.0\" " ++
            "IsTabStop=\"False\" AllowFocusOnInteraction=\"False\" Padding=\"0,0,4,0\">"
    else
        "<ScrollViewer VerticalScrollBarVisibility=\"Auto\" HorizontalScrollBarVisibility=\"Auto\" " ++
            "VerticalScrollMode=\"Auto\" HorizontalScrollMode=\"Auto\" " ++
            "ZoomMode=\"Enabled\" MinZoomFactor=\"1.0\" MaxZoomFactor=\"4.0\" " ++
            "IsTabStop=\"False\" AllowFocusOnInteraction=\"False\" Padding=\"0,0,4,0\">");

    var stack_open_buf: [128]u8 = undefined;
    const stack_open = std.fmt.bufPrint(
        &stack_open_buf,
        "<StackPanel x:Name=\"SlotImageStack\" Orientation=\"Vertical\" Spacing=\"8\" Width=\"{d}\" HorizontalAlignment=\"Left\">",
        .{width_px},
    ) catch unreachable;
    try out.appendSlice(allocator, stack_open);

    for (0..count) |idx| {
        try out.appendSlice(
            allocator,
            "<Border Background=\"#0B0D13\" BorderBrush=\"#1F2636\" BorderThickness=\"1\" CornerRadius=\"6\" Padding=\"6\">",
        );
        var name_buf: [64]u8 = undefined;
        const img_name = std.fmt.bufPrint(&name_buf, "SlotPreviewImage{d}", .{idx}) catch unreachable;
        if (count > 1) {
            var badge_buf: [32]u8 = undefined;
            const badge = std.fmt.bufPrint(&badge_buf, "{d} / {d}", .{ idx + 1, count }) catch unreachable;
            try out.appendSlice(allocator, "<StackPanel Orientation=\"Vertical\" Spacing=\"4\">");
            try out.appendSlice(
                allocator,
                "<TextBlock FontSize=\"11\" FontWeight=\"SemiBold\" Foreground=\"#94A3B8\" HorizontalAlignment=\"Right\" Text=\"",
            );
            try out.appendSlice(allocator, badge);
            try out.appendSlice(allocator, "\"/><Image x:Name=\"");
            try out.appendSlice(allocator, img_name);
            try out.appendSlice(allocator, "\" Stretch=\"Uniform\" HorizontalAlignment=\"Stretch\"/></StackPanel>");
        } else {
            try out.appendSlice(allocator, "<Image x:Name=\"");
            try out.appendSlice(allocator, img_name);
            try out.appendSlice(allocator, "\" Stretch=\"Uniform\" HorizontalAlignment=\"Stretch\" VerticalAlignment=\"Center\"/>");
        }
        try out.appendSlice(allocator, "</Border>");
    }
    try out.appendSlice(allocator, "</StackPanel></ScrollViewer>");

    if (has_caption) {
        try out.appendSlice(allocator, "</Grid>");
    }
    try out.appendSlice(allocator, "</Border>");
    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Web previews (`SET_TAB_WEB`): a live WebView2 page in the slot
// ---------------------------------------------------------------------------

pub const WebValidationError = error{
    EmptyUrl,
    UrlTooLarge,
    UrlSchemeNotAllowed,
    InvalidUrl,
};

pub const ParseWebError = WebValidationError || error{
    InvalidWebUsage,
    InvalidEdge,
    InvalidSize,
    InvalidBase64,
    InvalidUtf8,
    NullByte,
    ControlCharForbidden,
    CaptionTooLarge,
    OutOfMemory,
};

pub const ParsedWebRequest = struct {
    tab_selector: []const u8,
    edge: Edge,
    size: SizeSpec,
    /// `null` when clearing the slot (`clear` or `size == 0`).
    web: ?WebPayload,

    pub fn deinit(self: *ParsedWebRequest, allocator: Allocator) void {
        if (self.web) |*w| {
            w.deinit(allocator);
            self.web = null;
        }
    }
};

/// Length of the `http://` / `https://` prefix of `url`, or null for any
/// other scheme (`file:`, `javascript:`, `data:`, `ms-appx:`, ...).
pub fn webUrlSchemeLen(url: []const u8) ?usize {
    if (url.len >= 8 and std.ascii.eqlIgnoreCase(url[0..8], "https://")) return 8;
    if (url.len >= 7 and std.ascii.eqlIgnoreCase(url[0..7], "http://")) return 7;
    return null;
}

/// Pure syntax validation for `SET_TAB_WEB` URLs.
///
/// Accepts only absolute `http://` or `https://` URLs with a non-empty host and
/// no user info (`user@host` can disguise the real host). The whole URL must be
/// printable ASCII without spaces, quotes, angle brackets, backslashes or
/// backticks: non-ASCII has to be percent-encoded. Everything else
/// (`file:`, `javascript:`, `data:`, relative URLs, ...) is rejected.
pub fn validateWebUrl(url: []const u8) WebValidationError!void {
    if (url.len == 0) return error.EmptyUrl;
    if (url.len > MAX_WEB_URL_BYTES) return error.UrlTooLarge;
    for (url) |c| {
        if (c <= 0x20 or c >= 0x7F) return error.InvalidUrl;
        switch (c) {
            '"', '\'', '<', '>', '\\', '`', '|' => return error.InvalidUrl,
            else => {},
        }
    }
    const scheme_len = webUrlSchemeLen(url) orelse return error.UrlSchemeNotAllowed;
    const rest = url[scheme_len..];
    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0) return error.InvalidUrl;
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;
    // Host part (before an optional `:port`) must not be empty.
    const host_end = if (authority[0] == '[')
        (std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidUrl) + 1
    else
        std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
    if (host_end == 0) return error.InvalidUrl;
    if (host_end < authority.len) {
        if (authority[host_end] != ':') return error.InvalidUrl;
        const port = authority[host_end + 1 ..];
        if (port.len == 0 or port.len > 5) return error.InvalidUrl;
        for (port) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
    }
}

/// Decode an optional Base64 caption field shared by the web preview parser.
fn decodeWebCaption(allocator: Allocator, raw_untrimmed: []const u8) ParseWebError!?[]u8 {
    const cap_raw = std.mem.trim(u8, raw_untrimmed, " \t\r\n");
    if (cap_raw.len == 0) return null;
    if (cap_raw.len > MAX_IMAGE_CAPTION_B64_BYTES) return error.CaptionTooLarge;
    const decoder = std.base64.standard.Decoder;
    const cap_len = decoder.calcSizeForSlice(cap_raw) catch return error.InvalidBase64;
    if (cap_len > MAX_IMAGE_CAPTION_BYTES) return error.CaptionTooLarge;
    if (cap_len == 0) return null;
    const cap_buf = try allocator.alloc(u8, cap_len);
    errdefer allocator.free(cap_buf);
    decoder.decode(cap_buf, cap_raw) catch return error.InvalidBase64;
    if (std.mem.indexOfScalar(u8, cap_buf, 0) != null) return error.NullByte;
    if (!std.unicode.utf8ValidateSlice(cap_buf)) return error.InvalidUtf8;
    for (cap_buf) |c| {
        if (c < 0x20 and c != '\t') return error.ControlCharForbidden;
    }
    return cap_buf;
}

/// Parse `SET_TAB_WEB|<tab>|<edge>|<size>|<url_b64|clear>[|<caption_b64>]`.
pub fn parseWebRequest(allocator: Allocator, req: []const u8) ParseWebError!ParsedWebRequest {
    var it = std.mem.splitScalar(u8, req, '|');
    const cmd = it.next() orelse return error.InvalidWebUsage;
    if (!std.mem.eql(u8, cmd, "SET_TAB_WEB")) return error.InvalidWebUsage;

    const tab_sel = std.mem.trim(u8, it.next() orelse return error.InvalidWebUsage, " \t\r\n");
    if (tab_sel.len == 0) return error.InvalidWebUsage;

    const edge_raw = it.next() orelse return error.InvalidWebUsage;
    const size_raw = it.next() orelse return error.InvalidWebUsage;
    const url_raw = std.mem.trim(u8, it.next() orelse return error.InvalidWebUsage, " \t\r\n");
    const caption_raw_opt = it.next();
    if (it.next() != null) return error.InvalidWebUsage;

    const edge = Edge.parse(edge_raw) orelse return error.InvalidEdge;
    const size = SizeSpec.parse(size_raw) orelse return error.InvalidSize;

    if (std.ascii.eqlIgnoreCase(url_raw, "clear") or (size == .px and size.px == 0)) {
        return .{ .tab_selector = tab_sel, .edge = edge, .size = .{ .px = 0 }, .web = null };
    }

    if (url_raw.len == 0) return error.EmptyUrl;
    if (url_raw.len > MAX_WEB_URL_B64_BYTES) return error.UrlTooLarge;

    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(url_raw) catch return error.InvalidBase64;
    if (decoded_len == 0) return error.EmptyUrl;
    if (decoded_len > MAX_WEB_URL_BYTES) return error.UrlTooLarge;

    const url_buf = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(url_buf);
    decoder.decode(url_buf, url_raw) catch return error.InvalidBase64;
    try validateWebUrl(url_buf);

    const caption = if (caption_raw_opt) |raw| try decodeWebCaption(allocator, raw) else null;

    return .{
        .tab_selector = tab_sel,
        .edge = edge,
        .size = size,
        .web = .{ .url_utf8 = url_buf, .caption_utf8 = caption },
    };
}

/// Where `FOCUS_TAB_WEB` puts the keyboard: a web preview edge, or back on the
/// terminal.
pub const FocusTarget = enum {
    right,
    bottom,
    terminal,

    pub fn parse(raw: []const u8) ?FocusTarget {
        const v = std.mem.trim(u8, raw, " \t\r\n");
        inline for (.{ .right, .bottom, .terminal }) |t| {
            if (std.ascii.eqlIgnoreCase(v, @tagName(t))) return t;
        }
        return null;
    }

    pub fn edge(self: FocusTarget) ?Edge {
        return switch (self) {
            .right => .right,
            .bottom => .bottom,
            .terminal => null,
        };
    }
};

pub const ParseFocusError = error{ InvalidFocusUsage, InvalidFocusTarget };

pub const ParsedFocusRequest = struct {
    tab_selector: []const u8,
    target: FocusTarget,
};

/// `FOCUS_TAB_WEB|<tab>|<right|bottom|terminal>`: give the keyboard to the web
/// preview on that edge, or back to the terminal.
pub fn parseFocusRequest(req: []const u8) ParseFocusError!ParsedFocusRequest {
    var it = std.mem.splitScalar(u8, std.mem.trimRight(u8, req, "\r\n"), '|');
    const cmd = it.next() orelse return error.InvalidFocusUsage;
    if (!std.mem.eql(u8, cmd, "FOCUS_TAB_WEB")) return error.InvalidFocusUsage;
    const tab_sel = std.mem.trim(u8, it.next() orelse return error.InvalidFocusUsage, " \t");
    if (tab_sel.len == 0) return error.InvalidFocusUsage;
    const target_raw = it.next() orelse return error.InvalidFocusUsage;
    if (it.next() != null) return error.InvalidFocusUsage;
    const target = FocusTarget.parse(target_raw) orelse return error.InvalidFocusTarget;
    return .{ .tab_selector = tab_sel, .target = target };
}

/// Pack (tab id, target) into the LPARAM of WM_APP_CONTROL_ACTION.
pub fn packFocusParam(tab_id: u64, target: FocusTarget) usize {
    return (@as(usize, @intCast(tab_id)) << 2) | @intFromEnum(target);
}

pub fn unpackFocusParam(param: usize) struct { tab_id: u64, target: FocusTarget } {
    const raw: u2 = @truncate(param);
    return .{
        .tab_id = @intCast(param >> 2),
        .target = if (raw <= @intFromEnum(FocusTarget.terminal)) @enumFromInt(raw) else .terminal,
    };
}

/// Which edge's web preview should get the keyboard back when the window is
/// activated again: the one that had focus when the window was left.
pub fn webFocusEdge(right_has_web: bool, right_focused: bool, bottom_has_web: bool, bottom_focused: bool) ?Edge {
    if (right_has_web and right_focused) return .right;
    if (bottom_has_web and bottom_focused) return .bottom;
    return null;
}

/// Environment variable that overrides WebView2 Runtime detection
/// (`missing` / `present`), so the "no runtime" path can be tested on a PC
/// that has the runtime installed.
pub const WEBVIEW2_RUNTIME_OVERRIDE_ENV = "GHOSTTY_WEBVIEW2_RUNTIME";

/// True when `GetAvailableBrowserVersionString` reported a real runtime:
/// Microsoft treats an empty value or `0.0.0.0` as "not installed".
pub fn isUsableBrowserVersion(version: []const u8) bool {
    const v = std.mem.trim(u8, version, " \t\r\n");
    return v.len > 0 and !std.mem.eql(u8, v, "0.0.0.0");
}

/// Decode `GHOSTTY_WEBVIEW2_RUNTIME`: `missing` forces "no runtime",
/// `present` forces "runtime installed", anything else means "detect".
pub fn webView2RuntimeOverride(value: ?[]const u8) ?bool {
    const v = std.mem.trim(u8, value orelse return null, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(v, "missing")) return false;
    if (std.ascii.eqlIgnoreCase(v, "present")) return true;
    return null;
}

var webview2_runtime_found = std.atomic.Value(bool).init(false);

/// WebView2 reads its profile location from this variable when the control
/// creates its environment.
pub const WEBVIEW2_USER_DATA_ENV = "WEBVIEW2_USER_DATA_FOLDER";
/// Profile folder under %LOCALAPPDATA%, shared by every Ghostty build folder
/// (worktree, canary, installed), so sign-ins survive restarts and rebuilds.
pub const WEBVIEW2_USER_DATA_SUBDIR = "ghostty-win\\webview2";

/// The profile folder to use, or null to leave WebView2's choice alone:
/// - `existing` (a user-set WEBVIEW2_USER_DATA_FOLDER) wins, so it is not
///   overwritten;
/// - without %LOCALAPPDATA% there is nothing sensible to pin to.
/// Caller frees the result.
pub fn resolveWebViewUserDataFolder(alloc: Allocator, existing: ?[]const u8, local_app_data: ?[]const u8) Allocator.Error!?[]u8 {
    if (existing) |e| if (std.mem.trim(u8, e, " \t").len > 0) return null;
    const base_raw = local_app_data orelse return null;
    const base = std.mem.trimRight(u8, std.mem.trim(u8, base_raw, " \t"), "\\/");
    if (base.len == 0) return null;
    return try std.fmt.allocPrint(alloc, "{s}\\{s}", .{ base, WEBVIEW2_USER_DATA_SUBDIR });
}

var webview_profile_pinned = std.atomic.Value(bool).init(false);

/// Point WebView2 at the shared profile folder (creating it) before the first
/// WebView2 control of the process is created. Runs once; later calls are
/// no-ops. Failures only cost persistence: WebView2 then falls back to its
/// default folder next to the exe.
pub fn pinWebViewUserDataFolder() void {
    if (webview_profile_pinned.swap(true, .acq_rel)) return;
    const alloc = std.heap.page_allocator;
    const existing = std.process.getEnvVarOwned(alloc, WEBVIEW2_USER_DATA_ENV) catch null;
    defer if (existing) |e| alloc.free(e);
    const lad = std.process.getEnvVarOwned(alloc, "LOCALAPPDATA") catch null;
    defer if (lad) |l| alloc.free(l);
    const folder = (resolveWebViewUserDataFolder(alloc, existing, lad) catch null) orelse {
        log.info("tab_slot: webview2 user data folder left as is (existing={?s})", .{existing});
        return;
    };
    defer alloc.free(folder);
    std.fs.cwd().makePath(folder) catch |err| {
        log.warn("tab_slot: webview2 user data folder {s} not created: {}", .{ folder, err });
        return;
    };
    const name_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, WEBVIEW2_USER_DATA_ENV) catch return;
    defer alloc.free(name_w);
    const value_w = std.unicode.utf8ToUtf16LeAllocZ(alloc, folder) catch return;
    defer alloc.free(value_w);
    if (SetEnvironmentVariableW(name_w.ptr, value_w.ptr) == 0) {
        log.warn("tab_slot: SetEnvironmentVariableW({s}) failed", .{WEBVIEW2_USER_DATA_ENV});
        return;
    }
    log.info("tab_slot: webview2 user data folder={s}", .{folder});
}

extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) std.os.windows.BOOL;

/// Whether a WebView2 Runtime (Edge) is installed, so `SET_TAB_WEB` can answer
/// `ERR|webview2_runtime_missing` instead of leaving a blank slot. Uses
/// `CoreWebView2Environment.GetAvailableBrowserVersionString()`, the check
/// Microsoft recommends over registry keys. Runs on a short-lived MTA thread so
/// it never depends on the caller's COM apartment; a positive answer is cached.
pub fn webView2RuntimeAvailable() bool {
    const override_raw = std.process.getEnvVarOwned(std.heap.page_allocator, WEBVIEW2_RUNTIME_OVERRIDE_ENV) catch null;
    defer if (override_raw) |o| std.heap.page_allocator.free(o);
    if (webView2RuntimeOverride(override_raw)) |forced| return forced;
    if (webview2_runtime_found.load(.acquire)) return true;

    var found = false;
    const t = std.Thread.spawn(.{}, probeWebView2Runtime, .{&found}) catch return false;
    t.join();
    if (found) webview2_runtime_found.store(true, .release);
    return found;
}

/// The WebView2 WinRT component shipped next to ghostty.exe (see
/// xaml/prebuilt/runtime/x64). WinUI's WebView2 control needs it there.
pub const WEBVIEW2_CORE_DLL = "Microsoft.Web.WebView2.Core.dll";

const DllGetActivationFactoryFn = *const fn (?*anyopaque, *?*anyopaque) callconv(.winapi) i32;

/// Load `Microsoft.Web.WebView2.Core.dll` from the exe folder by full path and
/// get the `CoreWebView2Environment` statics from it. Going through
/// RoGetActivationFactory fails here with 0x8007007E (the DLL-name lookup does
/// not see app-local DLLs, microsoft/microsoft-ui-xaml#12158); loading by full
/// path is the documented workaround and also keeps the module loaded for the
/// WebView2 control that is created afterwards.
fn webView2EnvironmentStatics() ?*com_native.ICoreWebView2EnvironmentStatics {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_dir = std.fs.selfExeDirPath(&path_buf) catch return null;
    var full_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const full = std.fmt.bufPrint(&full_buf, "{s}\\{s}", .{ exe_dir, WEBVIEW2_CORE_DLL }) catch return null;
    var wbuf: [std.fs.max_path_bytes + 64:0]u16 = undefined;
    const wlen = std.unicode.utf8ToUtf16Le(&wbuf, full) catch return null;
    wbuf[wlen] = 0;
    const module = std.os.windows.kernel32.LoadLibraryW(wbuf[0..wlen :0].ptr) orelse {
        log.warn("tab_slot: {s} not loadable from {s}", .{ WEBVIEW2_CORE_DLL, exe_dir });
        return null;
    };
    const get_factory: DllGetActivationFactoryFn = @ptrCast(std.os.windows.kernel32.GetProcAddress(module, "DllGetActivationFactory") orelse return null);
    const cls = winrt.hstring("Microsoft.Web.WebView2.Core.CoreWebView2Environment") catch return null;
    defer winrt.deleteHString(cls);
    var factory: ?*anyopaque = null;
    if (get_factory(@ptrCast(cls), &factory) < 0) return null;
    const unk: *gen.IUnknown = @ptrCast(@alignCast(factory orelse return null));
    defer unk.release();
    return unk.queryInterface(com_native.ICoreWebView2EnvironmentStatics) catch null;
}

fn probeWebView2Runtime(found: *bool) void {
    const hr_init = winrt.RoInitialize(1); // RO_INIT_MULTITHREADED
    defer if (hr_init >= 0) winrt.RoUninitialize();
    const statics = webView2EnvironmentStatics() orelse {
        log.warn("tab_slot: WebView2 core component unavailable", .{});
        return;
    };
    defer statics.release();
    const ver_h = statics.GetAvailableBrowserVersionString() catch |err| {
        log.warn("tab_slot: no WebView2 Runtime: {}", .{err});
        return;
    };
    const h = ver_h orelse return;
    defer winrt.deleteHString(@ptrCast(h));
    var buf: [64]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&buf, winrt.hstringSliceRaw(h)) catch return;
    found.* = isUsableBrowserVersion(buf[0..n]);
    log.info("tab_slot: WebView2 Runtime version={s}", .{buf[0..n]});
}

/// A web page has no natural width/height, so an `auto` slot (Grid `Auto`
/// track) would shrink to its minimum. For web previews `auto` means "as large
/// as the cap allows": the full `max_ratio` share of the window. Pixel sizes
/// pass through (computeTrack clamps them later).
pub fn resolveWebSlotSize(size: SizeSpec, edge: Edge, avail_w_dip: f64, avail_h_dip: f64, max_ratio: f64) SizeSpec {
    return switch (size) {
        .px => size,
        .auto => blk: {
            const track = switch (edge) {
                .right => computeTrackWithRatio(.auto, avail_w_dip, FALLBACK_WIDTH_DIP, max_ratio),
                .bottom => computeTrackWithRatio(.auto, avail_h_dip, FALLBACK_HEIGHT_DIP, max_ratio),
            };
            break :blk .{ .px = @intFromFloat(@max(1.0, track.max_dip)) };
        },
    };
}

/// AutomationId of the WebView2 control, so UIA tests can find it.
pub const WEBVIEW_AUTOMATION_ID = "TabSlotWebView";

/// Build the trusted dark-frame XAML for a web preview: a caption row (the
/// caption, or the URL itself) on top so the close button never covers the
/// page, and a `WebView2` filling the rest with `Source` set to the validated,
/// XML-escaped URL. The WebView2 keeps pointer and keyboard input so the page
/// can be clicked, scrolled and typed into (for example a sign-in form).
pub fn buildWebFrameXaml(
    allocator: Allocator,
    edge: Edge,
    url_utf8: []const u8,
    caption_utf8: ?[]const u8,
) ![]u8 {
    try validateWebUrl(url_utf8);
    var out = std.ArrayListUnmanaged(u8){};
    errdefer out.deinit(allocator);

    try out.appendSlice(
        allocator,
        "<Border xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" " ++
            "xmlns:x=\"http://schemas.microsoft.com/winfx/2006/xaml\" " ++
            "Background=\"#11141C\" BorderBrush=\"#2A3142\" BorderThickness=\"",
    );
    try out.appendSlice(allocator, switch (edge) {
        .right => "1,0,0,0",
        .bottom => "0,1,0,0",
    });
    try out.appendSlice(
        allocator,
        "\" Padding=\"10\"><Grid RowSpacing=\"8\">" ++
            "<Grid.RowDefinitions><RowDefinition Height=\"Auto\"/><RowDefinition Height=\"*\"/></Grid.RowDefinitions>" ++
            "<Border Grid.Row=\"0\" Background=\"#181D2B\" BorderBrush=\"#2A3347\" BorderThickness=\"1\" CornerRadius=\"6\" Padding=\"10,6,36,6\">" ++
            "<TextBlock FontSize=\"12\" FontWeight=\"SemiBold\" Foreground=\"#E2E8F0\" TextTrimming=\"CharacterEllipsis\" Text=\"",
    );
    const caption_trimmed = if (caption_utf8) |c| std.mem.trim(u8, c, " \t") else "";
    try appendXmlEscaped(allocator, &out, if (caption_trimmed.len > 0) caption_trimmed else url_utf8);
    try out.appendSlice(
        allocator,
        "\"/></Border>" ++
            "<WebView2 x:Name=\"SlotWebView\" Grid.Row=\"1\" AutomationProperties.AutomationId=\"" ++ WEBVIEW_AUTOMATION_ID ++ "\" " ++
            "AllowFocusOnInteraction=\"True\" HorizontalAlignment=\"Stretch\" VerticalAlignment=\"Stretch\" Source=\"",
    );
    try appendXmlEscaped(allocator, &out, url_utf8);
    try out.appendSlice(allocator, "\"/></Grid></Border>");
    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// External DirectComposition surface (`SET_TAB_SURFACE`)
// ---------------------------------------------------------------------------

pub const SURFACE_AUTOMATION_ID = "TabSlotSurface";

pub const ParseSurfaceError = error{
    InvalidSurfaceUsage,
    InvalidEdge,
    InvalidSize,
    InvalidPid,
    InvalidHandle,
    InvalidBase64,
    InvalidUtf8,
    NullByte,
    ControlCharForbidden,
    CaptionTooLarge,
    OutOfMemory,
};

pub const DuplicateHandleError = error{
    InvalidPid,
    InvalidHandle,
    OpenProcessFailed,
    DuplicateHandleFailed,
};

pub const ParsedSurfaceParams = struct {
    pid: u32,
    remote_handle: usize,
    caption_utf8: ?[]u8 = null,

    pub fn deinit(self: *ParsedSurfaceParams, allocator: Allocator) void {
        if (self.caption_utf8) |c| allocator.free(c);
        self.* = undefined;
    }
};

pub const ParsedSurfaceRequest = struct {
    tab_selector: []const u8,
    edge: Edge,
    size: SizeSpec,
    /// `null` when clearing the slot (`clear` or `size == 0`).
    surface: ?ParsedSurfaceParams,

    pub fn deinit(self: *ParsedSurfaceRequest, allocator: Allocator) void {
        if (self.surface) |*s| {
            s.deinit(allocator);
            self.surface = null;
        }
    }
};

/// Parse `SET_TAB_SURFACE|<tab>|<edge>|<size>|<pid>|<handle_hex>[|<caption_b64>]`
/// or `SET_TAB_SURFACE|<tab>|<edge>|<size>|clear`.
pub fn parseSurfaceRequest(allocator: Allocator, req: []const u8) ParseSurfaceError!ParsedSurfaceRequest {
    var it = std.mem.splitScalar(u8, req, '|');
    const cmd = it.next() orelse return error.InvalidSurfaceUsage;
    if (!std.mem.eql(u8, cmd, "SET_TAB_SURFACE")) return error.InvalidSurfaceUsage;

    const tab_sel = std.mem.trim(u8, it.next() orelse return error.InvalidSurfaceUsage, " \t\r\n");
    if (tab_sel.len == 0) return error.InvalidSurfaceUsage;

    const edge_raw = it.next() orelse return error.InvalidSurfaceUsage;
    const size_raw = it.next() orelse return error.InvalidSurfaceUsage;
    const pid_raw = std.mem.trim(u8, it.next() orelse return error.InvalidSurfaceUsage, " \t\r\n");
    const handle_raw_opt = it.next();
    const caption_raw_opt = it.next();
    if (it.next() != null) return error.InvalidSurfaceUsage;

    const edge = Edge.parse(edge_raw) orelse return error.InvalidEdge;
    const size = SizeSpec.parse(size_raw) orelse return error.InvalidSize;

    if (std.ascii.eqlIgnoreCase(pid_raw, "clear") or
        std.ascii.eqlIgnoreCase(pid_raw, "none") or
        (size == .px and size.px == 0))
    {
        return .{ .tab_selector = tab_sel, .edge = edge, .size = .{ .px = 0 }, .surface = null };
    }

    const pid = std.fmt.parseInt(u32, pid_raw, 10) catch return error.InvalidPid;
    if (pid == 0) return error.InvalidPid;

    const handle_raw = std.mem.trim(u8, handle_raw_opt orelse return error.InvalidSurfaceUsage, " \t\r\n");
    const hex_str = if (handle_raw.len >= 2 and handle_raw[0] == '0' and (handle_raw[1] == 'x' or handle_raw[1] == 'X'))
        handle_raw[2..]
    else
        handle_raw;
    if (hex_str.len == 0) return error.InvalidHandle;
    const remote_handle = std.fmt.parseInt(usize, hex_str, 16) catch return error.InvalidHandle;
    if (remote_handle == 0) return error.InvalidHandle;

    const caption: ?[]u8 = if (caption_raw_opt) |raw|
        decodeWebCaption(allocator, raw) catch |err| switch (err) {
            error.CaptionTooLarge => return error.CaptionTooLarge,
            error.InvalidBase64 => return error.InvalidBase64,
            error.NullByte => return error.NullByte,
            error.InvalidUtf8 => return error.InvalidUtf8,
            error.ControlCharForbidden => return error.ControlCharForbidden,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidSurfaceUsage,
        }
    else
        null;

    return .{
        .tab_selector = tab_sel,
        .edge = edge,
        .size = size,
        .surface = .{
            .pid = pid,
            .remote_handle = remote_handle,
            .caption_utf8 = caption,
        },
    };
}

/// Duplicate a DirectComposition surface handle from process `pid` into the
/// current Ghostty process synchronously. Caller owns the returned handle.
pub fn duplicateSurfaceHandle(pid: u32, remote_handle_val: usize) DuplicateHandleError!os.HANDLE {
    if (pid == 0) return error.InvalidPid;
    if (remote_handle_val == 0) return error.InvalidHandle;

    const is_self = (pid == os.GetCurrentProcessId());
    const src_proc = if (is_self)
        os.GetCurrentProcess()
    else
        os.OpenProcess(os.PROCESS_DUP_HANDLE, 0, pid) orelse return error.OpenProcessFailed;
    defer if (!is_self) std.os.windows.CloseHandle(src_proc);

    const src_handle: os.HANDLE = @ptrFromInt(remote_handle_val);
    var dup_handle: ?os.HANDLE = null;
    const ok = os.DuplicateHandle(
        src_proc,
        src_handle,
        os.GetCurrentProcess(),
        &dup_handle,
        0,
        0,
        os.DUPLICATE_SAME_ACCESS,
    );
    if (ok == 0) return error.DuplicateHandleFailed;
    return dup_handle orelse return error.DuplicateHandleFailed;
}

/// Build the trusted dark-frame XAML for an external DirectComposition surface
/// (`SET_TAB_SURFACE`). `SwapChainPanel` MUST NOT have a `Background` attribute
/// because setting a XAML brush on `SwapChainPanel` occludes or breaks
/// `ISwapChainPanelNative2::SetSwapChainHandle` composition output.
pub fn buildSurfaceFrameXaml(
    allocator: Allocator,
    edge: Edge,
    caption_utf8: ?[]const u8,
) ![]u8 {
    var out = std.ArrayListUnmanaged(u8){};
    errdefer out.deinit(allocator);

    try out.appendSlice(
        allocator,
        "<Border xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" " ++
            "xmlns:x=\"http://schemas.microsoft.com/winfx/2006/xaml\" " ++
            "Background=\"#11141C\" BorderBrush=\"#2A3142\" BorderThickness=\"",
    );
    try out.appendSlice(allocator, switch (edge) {
        .right => "1,0,0,0",
        .bottom => "0,1,0,0",
    });
    try out.appendSlice(allocator, "\" Padding=\"6\">");

    const caption = std.mem.trim(u8, caption_utf8 orelse "", " \t");
    try out.appendSlice(allocator, "<Grid>" ++
        "<Grid.RowDefinitions><RowDefinition Height=\"Auto\"/><RowDefinition Height=\"*\"/></Grid.RowDefinitions>" ++
        "<ContentControl x:Name=\"SlotSurfaceCaption\" IsTabStop=\"False\" IsHitTestVisible=\"False\" " ++
        "Background=\"#181D2B\" BorderBrush=\"#2A3347\" BorderThickness=\"1\" CornerRadius=\"6\" " ++
        "Padding=\"10,6,36,6\" Margin=\"0,0,0,8\" HorizontalContentAlignment=\"Stretch\" ");
    if (caption.len == 0) try out.appendSlice(allocator, "Visibility=\"Collapsed\" ");
    try out.appendSlice(allocator, "Content=\"");
    try appendXmlEscaped(allocator, &out, caption);
    try out.appendSlice(allocator, "\"><ContentControl.ContentTemplate><DataTemplate>" ++
        "<TextBlock FontSize=\"12\" FontWeight=\"SemiBold\" Foreground=\"#E2E8F0\" TextTrimming=\"CharacterEllipsis\" Text=\"{Binding}\"/>" ++
        "</DataTemplate></ContentControl.ContentTemplate></ContentControl>" ++
        "<Grid x:Name=\"SlotSurfaceHost\" Grid.Row=\"1\" AutomationProperties.AutomationId=\"" ++ SURFACE_AUTOMATION_ID ++ "\" " ++
        "HorizontalAlignment=\"Stretch\" VerticalAlignment=\"Stretch\">" ++
        "<Button x:Name=\"SlotSurfaceFocus\" " ++
        "AutomationProperties.Name=\"Surface preview\" IsTabStop=\"True\" IsHitTestVisible=\"False\" " ++
        "Width=\"1\" Height=\"1\" MinWidth=\"0\" MinHeight=\"0\" Padding=\"0\" Opacity=\"0\"/>" ++
        "</Grid>" ++
        "</Grid>");

    try out.appendSlice(allocator, "</Border>");
    return try out.toOwnedSlice(allocator);
}

pub fn errorWireMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidUsage => "ERR|usage: SET_TAB_SLOT|<tab>|<edge>|<size>|<b64_xaml|clear>\n",
        error.InvalidFocusUsage => "ERR|usage: FOCUS_TAB_WEB|<tab>|<right|bottom|terminal>\n",
        error.InvalidFocusTarget => "ERR|invalid_focus_target\n",
        error.InvalidImageUsage => "ERR|usage: SET_TAB_IMAGE|<tab>|<edge>|<size>|<path_b64|clear>[|<caption_b64>]\n",
        error.InvalidEdge => "ERR|invalid_edge\n",
        error.InvalidSize => "ERR|invalid_size\n",
        error.PayloadTooLarge, error.TooLarge => "ERR|xaml_too_large\n",
        error.InvalidBase64 => "ERR|invalid_base64\n",
        error.EmptyXaml => "ERR|empty_xaml\n",
        error.InvalidUtf8 => "ERR|invalid_utf8\n",
        error.NullByte => "ERR|null_byte\n",
        error.ControlCharForbidden => "ERR|control_char_forbidden\n",
        error.MalformedMarkup => "ERR|malformed_xaml\n",
        error.DoctypeForbidden => "ERR|doctype_forbidden\n",
        error.XClassForbidden => "ERR|x_class_forbidden\n",
        error.EventAttributeForbidden => "ERR|event_attr_forbidden\n",
        error.UriSchemeForbidden => "ERR|uri_scheme_forbidden\n",
        error.ForbiddenElement => "ERR|forbidden_element\n",
        error.EmptyImagePath => "ERR|empty_image_path\n",
        error.ImagePathTooLarge => "ERR|image_path_too_large\n",
        error.TooManyImagePages => "ERR|too_many_image_pages\n",
        error.ImagePathNotLocal => "ERR|image_path_not_local\n",
        error.ImageTraversalForbidden => "ERR|image_traversal_forbidden\n",
        error.UnsupportedImageExtension => "ERR|unsupported_image_ext\n",
        error.ImageNotFound => "ERR|image_not_found\n",
        error.ImageNotAFile => "ERR|image_not_a_file\n",
        error.CaptionTooLarge => "ERR|caption_too_large\n",
        error.InvalidWebUsage => "ERR|usage: SET_TAB_WEB|<tab>|<edge>|<size>|<url_b64|clear>[|<caption_b64>]\n",
        error.EmptyUrl => "ERR|empty_url\n",
        error.UrlTooLarge => "ERR|url_too_large\n",
        error.UrlSchemeNotAllowed => "ERR|url_scheme_not_allowed\n",
        error.InvalidUrl => "ERR|invalid_url\n",
        error.WebView2RuntimeMissing => "ERR|webview2_runtime_missing\n",
        error.InvalidSurfaceUsage => "ERR|usage: SET_TAB_SURFACE|<tab>|<edge>|<size>|<pid>|<handle_hex>[|<caption_b64>]\n",
        error.InvalidPid => "ERR|invalid_pid\n",
        error.InvalidHandle => "ERR|invalid_handle\n",
        error.OpenProcessFailed => "ERR|open_process_failed\n",
        error.DuplicateHandleFailed => "ERR|duplicate_handle_failed\n",
        error.InvalidLabelUsage => "ERR|usage: SET_TAB_LABEL|<tab>|<label_b64|clear>\n",
        error.EmptyLabel => "ERR|empty_label\n",
        error.LabelTooLarge => "ERR|label_too_large\n",
        error.QueueFull => "ERR|BUSY|slot_queue_full\n",
        else => "ERR|oom\n",
    };
}

pub const ParseLabelError = error{
    InvalidLabelUsage,
    EmptyLabel,
    LabelTooLarge,
    InvalidBase64,
    InvalidUtf8,
    NullByte,
    ControlCharForbidden,
    OutOfMemory,
};

pub const ParsedLabelRequest = struct {
    tab_selector: []const u8,
    /// `null` when clearing the pinned label (`clear`).
    label_utf8: ?[]u8,

    pub fn deinit(self: *ParsedLabelRequest, allocator: Allocator) void {
        if (self.label_utf8) |l| {
            allocator.free(l);
            self.label_utf8 = null;
        }
    }
};

/// Parse `SET_TAB_LABEL|<tab>|<label_b64|clear>`.
pub fn parseLabelRequest(allocator: Allocator, req: []const u8) ParseLabelError!ParsedLabelRequest {
    var it = std.mem.splitScalar(u8, req, '|');
    const cmd = it.next() orelse return error.InvalidLabelUsage;
    if (!std.mem.eql(u8, cmd, "SET_TAB_LABEL")) return error.InvalidLabelUsage;

    const tab_sel = std.mem.trim(u8, it.next() orelse return error.InvalidLabelUsage, " \t\r\n");
    if (tab_sel.len == 0) return error.InvalidLabelUsage;

    const label_raw = std.mem.trim(u8, it.next() orelse return error.InvalidLabelUsage, " \t\r\n");
    if (it.next() != null) return error.InvalidLabelUsage;

    if (std.ascii.eqlIgnoreCase(label_raw, "clear")) {
        return .{ .tab_selector = tab_sel, .label_utf8 = null };
    }
    if (label_raw.len == 0) return error.EmptyLabel;
    if (label_raw.len > MAX_TAB_LABEL_B64_BYTES) return error.LabelTooLarge;

    const decoder = std.base64.standard.Decoder;
    const decoded_len = decoder.calcSizeForSlice(label_raw) catch return error.InvalidBase64;
    if (decoded_len == 0) return error.EmptyLabel;
    if (decoded_len > MAX_TAB_LABEL_BYTES) return error.LabelTooLarge;

    const decoded = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(decoded);
    decoder.decode(decoded, label_raw) catch return error.InvalidBase64;

    if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.NullByte;
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidUtf8;
    for (decoded) |c| {
        if (c < 0x20 or c == 0x7F) return error.ControlCharForbidden;
    }

    const trimmed = std.mem.trim(u8, decoded, " \t");
    if (trimmed.len == 0) return error.EmptyLabel;

    return .{ .tab_selector = tab_sel, .label_utf8 = decoded };
}

pub const PendingLabelUpdate = struct {
    tab_id: u64,
    label_utf8: ?[]u8,
};

/// Coalescing queue for `SET_TAB_LABEL` keyed by `tab_id`.
pub const PendingLabelQueue = struct {
    lock: std.Thread.Mutex = .{},
    items: std.ArrayListUnmanaged(PendingLabelUpdate) = .{},

    /// Takes ownership of `label_utf8` on success. On error, caller retains ownership.
    pub fn upsert(
        self: *PendingLabelQueue,
        allocator: Allocator,
        tab_id: u64,
        label_utf8: ?[]u8,
    ) error{ QueueFull, OutOfMemory }!void {
        self.lock.lock();
        defer self.lock.unlock();

        for (self.items.items) |*entry| {
            if (entry.tab_id == tab_id) {
                if (entry.label_utf8) |old| allocator.free(old);
                entry.label_utf8 = label_utf8;
                return;
            }
        }

        if (self.items.items.len >= MAX_PENDING_SLOTS) {
            return error.QueueFull;
        }

        try self.items.append(allocator, .{
            .tab_id = tab_id,
            .label_utf8 = label_utf8,
        });
    }

    pub fn drainTake(self: *PendingLabelQueue) std.ArrayListUnmanaged(PendingLabelUpdate) {
        self.lock.lock();
        defer self.lock.unlock();
        const taken = self.items;
        self.items = .{};
        return taken;
    }

    pub fn clear(self: *PendingLabelQueue, allocator: Allocator) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |entry| {
            if (entry.label_utf8) |l| allocator.free(l);
        }
        self.items.deinit(allocator);
        self.items = .{};
    }

    pub fn len(self: *PendingLabelQueue) usize {
        self.lock.lock();
        defer self.lock.unlock();
        return self.items.items.len;
    }
};

/// Coalescing queue keyed by `(tab_id, edge)`.
/// Rapid updates to the same tab+edge overwrite the pending payload and free
/// the superseded buffer immediately so the UI thread never falls behind.
pub const PendingUpdate = struct {
    tab_id: u64,
    edge: Edge,
    size: SizeSpec,
    payload: Payload,
};

pub const PendingQueue = struct {
    lock: std.Thread.Mutex = .{},
    items: std.ArrayListUnmanaged(PendingUpdate) = .{},

    /// Takes ownership of `payload` on success. On error, caller retains ownership.
    pub fn upsert(
        self: *PendingQueue,
        allocator: Allocator,
        tab_id: u64,
        edge: Edge,
        size: SizeSpec,
        payload: Payload,
    ) error{ QueueFull, OutOfMemory }!void {
        self.lock.lock();
        defer self.lock.unlock();

        for (self.items.items) |*entry| {
            if (entry.tab_id == tab_id and entry.edge == edge) {
                entry.payload.deinit(allocator);
                entry.size = size;
                entry.payload = payload;
                return;
            }
        }

        if (self.items.items.len >= MAX_PENDING_SLOTS) {
            return error.QueueFull;
        }

        try self.items.append(allocator, .{
            .tab_id = tab_id,
            .edge = edge,
            .size = size,
            .payload = payload,
        });
    }

    /// Atomically take all queued items for UI-thread draining.
    /// Caller owns the returned list and every `Payload` inside it.
    pub fn drainTake(self: *PendingQueue) std.ArrayListUnmanaged(PendingUpdate) {
        self.lock.lock();
        defer self.lock.unlock();
        const taken = self.items;
        self.items = .{};
        return taken;
    }

    pub fn clear(self: *PendingQueue, allocator: Allocator) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.items.items) |*entry| {
            entry.payload.deinit(allocator);
        }
        self.items.deinit(allocator);
        self.items = .{};
    }

    pub fn len(self: *PendingQueue) usize {
        self.lock.lock();
        defer self.lock.unlock();
        return self.items.items.len;
    }
};

// ---------------------------------------------------------------------------
// Slot chrome: drag splitter + close button (trusted, internal XAML)
// ---------------------------------------------------------------------------

/// Thickness (DIP) of the invisible hit area of the drag splitter.
pub const SPLITTER_HIT_DIP: f64 = 8.0;
/// AutomationId of the close button, so UIA tests can find it.
pub const CLOSE_BUTTON_AUTOMATION_ID = "TabSlotCloseButton";
/// AutomationId of the drag splitter, so UIA tests can find it.
pub const SPLITTER_AUTOMATION_ID = "TabSlotSplitter";

/// XAML for the drag splitter on the inner edge of a slot: a transparent
/// (but hit-testable) 8 DIP strip with a 2 DIP visible grip line in the middle.
/// Right slot: vertical strip on its left edge. Bottom slot: horizontal strip on its top edge.
pub fn splitterXaml(edge: Edge) []const u8 {
    const xmlns = "xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" ";
    return switch (edge) {
        .right => "<Grid " ++ xmlns ++
            "AutomationProperties.AutomationId=\"" ++ SPLITTER_AUTOMATION_ID ++ "\" AutomationProperties.Name=\"Resize preview\" " ++
            "Width=\"8\" HorizontalAlignment=\"Left\" VerticalAlignment=\"Stretch\" Background=\"#01000000\">" ++
            "<Border Width=\"2\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Stretch\" Background=\"#3A4356\" IsHitTestVisible=\"False\"/></Grid>",
        .bottom => "<Grid " ++ xmlns ++
            "AutomationProperties.AutomationId=\"" ++ SPLITTER_AUTOMATION_ID ++ "\" AutomationProperties.Name=\"Resize preview\" " ++
            "Height=\"8\" HorizontalAlignment=\"Stretch\" VerticalAlignment=\"Top\" Background=\"#01000000\">" ++
            "<Border Height=\"2\" HorizontalAlignment=\"Stretch\" VerticalAlignment=\"Center\" Background=\"#3A4356\" IsHitTestVisible=\"False\"/></Grid>",
    };
}

/// XAML for the close button in the top-right corner of a slot, aligned with
/// the caption row of image previews (frame padding 10 + caption height ~30).
pub fn closeButtonXaml() []const u8 {
    return "<Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" " ++
        "AutomationProperties.AutomationId=\"" ++ CLOSE_BUTTON_AUTOMATION_ID ++ "\" AutomationProperties.Name=\"Close preview\" " ++
        "Width=\"26\" Height=\"26\" CornerRadius=\"4\" HorizontalAlignment=\"Right\" VerticalAlignment=\"Top\" " ++
        "Margin=\"0,12,14,0\" Background=\"#01000000\">" ++
        "<TextBlock Text=\"&#xE711;\" FontFamily=\"Segoe Fluent Icons,Segoe MDL2 Assets\" FontSize=\"10\" " ++
        "Foreground=\"#CBD5E1\" HorizontalAlignment=\"Center\" VerticalAlignment=\"Center\" IsHitTestVisible=\"False\"/></Grid>";
}

/// Per-edge interactive chrome. Lives inside `SurfaceSlots`, which lives inside
/// the heap-allocated Surface, so the pointer handed to XAML delegates stays valid.
pub const SlotChrome = struct {
    edge: Edge,
    slots: ?*SurfaceSlots = null,
    pdf_utf8: ?[]u8 = null,
    image_utf8: ?[]u8 = null,
    pdf_label: ?*com.IContentControl = null,
    image_label: ?*com.IContentControl = null,
    image_btn_uis: [3]?*com.IUIElement = .{ null, null, null },
    image_btn_tokens: [3]gen.EventRegistrationToken = .{ 0, 0, 0 },
    splitter: ?*winrt.IInspectable = null,
    splitter_panel: ?*com.IPanel = null,
    close: ?*winrt.IInspectable = null,
    close_panel: ?*com.IPanel = null,
    dragging: bool = false,
    /// Extent (DIP) chosen by dragging the splitter. Kept across previews and
    /// clears so the next preview opens at the size the user picked.
    user_extent: ?f64 = null,
    /// The WebView2 shown on this edge (web previews only).
    web: ?*com.IUIElement = null,
    web_cdp_view: ?*@import("web_cdp_winrt.zig").IWebView2 = null,
    /// The WebView2 had keyboard focus last (GotFocus without a LostFocus).
    web_focused: bool = false,
    /// External shared D3D11 texture surface shown on this edge (`SET_TAB_SURFACE`).
    surface_host: ?*winrt.IInspectable = null,
    surface_panel: ?*winrt.IInspectable = null,
    surface_native: ?*com.ISwapChainPanelNative = null,
    surface_d3d_device: ?*d3d.ID3D11Device = null,
    surface_d3d_ctx: ?*d3d.ID3D11DeviceContext = null,
    surface_swap_chain: ?*d3d.IDXGISwapChain1 = null,
    surface_swap_chain2: ?*d3d.IDXGISwapChain2 = null,
    surface_handle: ?os.HANDLE = null,
    surface_pid: u32 = 0,
    surface_tex_w: u32 = 0,
    surface_tex_h: u32 = 0,
    surface_drawn_w: f64 = 0,
    surface_drawn_h: f64 = 0,
    surface_last_req_w: u32 = 0,
    surface_last_req_h: u32 = 0,
    surface_loaded_token: gen.EventRegistrationToken = 0,
    surface_size_token: gen.EventRegistrationToken = 0,
    surface_size_on_host: bool = false,
    surface_ptr_tokens: [6]gen.EventRegistrationToken = .{ 0, 0, 0, 0, 0, 0 },
    surface_key_tokens: [2]gen.EventRegistrationToken = .{ 0, 0 },
    surface_focus: ?*com.IUIElement = null,
    surface_caption: ?*winrt.IInspectable = null,
    surface_caption_text: ?[]u8 = null,
    surface_dragging: bool = false,
    surface_bound: bool = false,

    fn releaseWeb(self: *SlotChrome) void {
        if (self.web_cdp_view) |view| view.release();
        self.web_cdp_view = null;
        if (self.web) |w| w.release();
        self.web = null;
        self.web_focused = false;
    }

    fn releaseSurface(self: *SlotChrome) void {
        if (self.surface_host) |host| {
            if (host.queryInterface(com.IUIElement)) |ue| {
                defer ue.release();
                if (self.surface_ptr_tokens[0] != 0) ue.RemovePointerPressed(self.surface_ptr_tokens[0]) catch {};
                if (self.surface_ptr_tokens[1] != 0) ue.RemovePointerMoved(self.surface_ptr_tokens[1]) catch {};
                if (self.surface_ptr_tokens[2] != 0) ue.RemovePointerReleased(self.surface_ptr_tokens[2]) catch {};
                if (self.surface_ptr_tokens[3] != 0) ue.RemovePointerWheelChanged(self.surface_ptr_tokens[3]) catch {};
                if (self.surface_ptr_tokens[4] != 0) ue.RemovePointerCanceled(self.surface_ptr_tokens[4]) catch {};
                if (self.surface_ptr_tokens[5] != 0) ue.RemovePointerCaptureLost(self.surface_ptr_tokens[5]) catch {};
                if (self.surface_key_tokens[0] != 0) ue.RemovePreviewKeyDown(self.surface_key_tokens[0]) catch {};
                if (self.surface_key_tokens[1] != 0) ue.RemovePreviewKeyUp(self.surface_key_tokens[1]) catch {};
            } else |_| {}
            if (self.surface_size_on_host and self.surface_size_token != 0) {
                if (host.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.RemoveSizeChanged(self.surface_size_token) catch {};
                } else |_| {}
            }
            _ = host.release();
            self.surface_host = null;
        }
        self.surface_ptr_tokens = .{ 0, 0, 0, 0, 0, 0 };
        self.surface_key_tokens = .{ 0, 0 };
        if (self.surface_focus) |focus| focus.release();
        self.surface_focus = null;
        if (self.surface_caption) |caption| _ = caption.release();
        self.surface_caption = null;
        if (self.surface_caption_text) |caption| std.heap.page_allocator.free(caption);
        self.surface_caption_text = null;
        if (self.surface_panel) |panel| {
            if (panel.queryInterface(com.IFrameworkElement)) |fe| {
                defer fe.release();
                if (self.surface_loaded_token != 0) fe.RemoveLoaded(self.surface_loaded_token) catch {};
                if (!self.surface_size_on_host and self.surface_size_token != 0) fe.RemoveSizeChanged(self.surface_size_token) catch {};
            } else |_| {}
        }
        self.surface_loaded_token = 0;
        self.surface_size_token = 0;
        self.surface_size_on_host = false;
        if (self.surface_native) |native| {
            // The panel owns its swap-chain reference. SetSwapChain(null)
            // can fault after the XAML Island starts tearing down.
            native.release();
            self.surface_native = null;
        }
        if (self.surface_swap_chain2) |sc2| {
            sc2.release();
            self.surface_swap_chain2 = null;
        }
        if (self.surface_swap_chain) |sc| {
            sc.release();
            self.surface_swap_chain = null;
        }
        if (self.surface_d3d_ctx) |ctx| {
            ctx.release();
            self.surface_d3d_ctx = null;
        }
        if (self.surface_d3d_device) |dev| {
            dev.release();
            self.surface_d3d_device = null;
        }
        if (self.surface_panel) |panel| {
            _ = panel.release();
            self.surface_panel = null;
        }
        self.surface_handle = null;
        self.surface_pid = 0;
        self.surface_tex_w = 0;
        self.surface_tex_h = 0;
        self.surface_drawn_w = 0;
        self.surface_drawn_h = 0;
        self.surface_last_req_w = 0;
        self.surface_last_req_h = 0;
        self.surface_dragging = false;
        self.surface_bound = false;
    }

    fn clearPdf(self: *SlotChrome) void {
        for (&self.image_btn_uis, &self.image_btn_tokens) |*ui_slot, *tok_slot| {
            if (ui_slot.*) |ui| {
                if (tok_slot.* != 0) ui.RemovePointerReleased(tok_slot.*) catch {};
                ui.release();
                ui_slot.* = null;
            }
            tok_slot.* = 0;
        }
        if (self.pdf_label) |label| label.release();
        self.pdf_label = null;
        if (self.image_label) |label| label.release();
        self.image_label = null;
        if (self.pdf_utf8) |pdf| std.heap.page_allocator.free(pdf);
        self.pdf_utf8 = null;
        if (self.image_utf8) |img| std.heap.page_allocator.free(img);
        self.image_utf8 = null;
    }

    fn deinit(self: *SlotChrome) void {
        self.clearPdf();
        self.releaseWeb();
        self.releaseSurface();
        if (self.splitter_panel) |p| p.release();
        if (self.close_panel) |p| p.release();
        if (self.splitter) |s| _ = s.release();
        if (self.close) |c| _ = c.release();
        self.splitter_panel = null;
        self.close_panel = null;
        self.splitter = null;
        self.close = null;
        self.dragging = false;
    }
};

const ChromePointerDelegate = gen.PointerEventHandlerImpl(SlotChrome, *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void);
const ChromeKeyDelegate = gen.KeyEventHandlerImpl(SlotChrome, *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void);
const ChromeTappedDelegate = gen.TappedEventHandlerImpl(SlotChrome, *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void);
const ChromeRoutedDelegate = gen.RoutedEventHandlerImpl(SlotChrome, *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void);
const ChromeSizeChangedDelegate = gen.SizeChangedEventHandlerImpl(SlotChrome, *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void);

/// Non-blocking background pipe dispatcher for external surface input and resize events.
/// Keeps all named-pipe I/O off the WinUI 3 UI STA thread (deadlock-discipline.md).
const SurfaceEventBus = struct {
    const CAP = 64;
    const Item = struct {
        pid: u32 = 0,
        len: u8 = 0,
        is_move: bool = false,
        is_resize: bool = false,
        buf: [160]u8 = undefined,
    };

    mutex: std.Thread.Mutex = .{},
    cond: std.Thread.Condition = .{},
    ring: [CAP]Item = undefined,
    head: usize = 0,
    count: usize = 0,
    started: bool = false,

    fn enqueue(self: *SurfaceEventBus, pid: u32, msg: []const u8, is_move: bool, is_resize: bool) void {
        if (pid == 0 or msg.len == 0 or msg.len > 160) return;
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.started) {
            self.started = true;
            const th = std.Thread.spawn(.{}, workerMain, .{self}) catch {
                self.started = false;
                return;
            };
            th.detach();
        }

        // Coalesce consecutive move events or any pending resize for the same client.
        if (is_move and self.count > 0) {
            const last_idx = (self.head + self.count - 1) % CAP;
            if (self.ring[last_idx].pid == pid and self.ring[last_idx].is_move) {
                @memcpy(self.ring[last_idx].buf[0..msg.len], msg);
                self.ring[last_idx].len = @intCast(msg.len);
                return;
            }
        }
        if (is_resize and self.count > 0) {
            var i: usize = 0;
            while (i < self.count) : (i += 1) {
                const idx = (self.head + i) % CAP;
                if (self.ring[idx].pid == pid and self.ring[idx].is_resize) {
                    @memcpy(self.ring[idx].buf[0..msg.len], msg);
                    self.ring[idx].len = @intCast(msg.len);
                    return;
                }
            }
        }

        if (self.count >= CAP) {
            if (is_move) return; // Never evict press/release/wheel/resize for a move.
            self.head = (self.head + 1) % CAP;
            self.count -= 1;
        }

        const tail = (self.head + self.count) % CAP;
        var item = Item{
            .pid = pid,
            .len = @intCast(msg.len),
            .is_move = is_move,
            .is_resize = is_resize,
        };
        @memcpy(item.buf[0..msg.len], msg);
        self.ring[tail] = item;
        self.count += 1;
        self.cond.signal();
    }

    fn workerMain(self: *SurfaceEventBus) void {
        while (true) {
            var item: Item = undefined;
            {
                self.mutex.lock();
                defer self.mutex.unlock();
                while (self.count == 0) {
                    self.cond.wait(&self.mutex);
                }
                item = self.ring[self.head];
                self.head = (self.head + 1) % CAP;
                self.count -= 1;
            }
            sendSurfaceEventBlocking(item.pid, item.buf[0..item.len]);
        }
    }

    fn sendSurfaceEventBlocking(pid: u32, msg: []const u8) void {
        var pipe_buf: [128]u8 = undefined;
        const pipe_name = std.fmt.bufPrintZ(&pipe_buf, "\\\\.\\pipe\\ghostty-surface-evt-{d}", .{pid}) catch return;
        var h = openEventPipe(pipe_name.ptr);
        if (h == os.INVALID_HANDLE_VALUE) {
            // Consecutive key messages can arrive before a single-instance
            // receiver has disconnected the previous client and listened again.
            // Wait only on the worker and skip a producer whose pipe disappeared.
            const ERROR_PIPE_BUSY = 231;
            if (os.GetLastError() != ERROR_PIPE_BUSY or os.WaitNamedPipeA(pipe_name.ptr, 20) == 0) return;
            h = openEventPipe(pipe_name.ptr);
            if (h == os.INVALID_HANDLE_VALUE) return;
        }
        defer std.os.windows.CloseHandle(h);
        var written: os.DWORD = 0;
        _ = os.WriteFile(h, msg.ptr, @intCast(msg.len), &written, null);
    }

    fn openEventPipe(name: [*:0]const u8) os.HANDLE {
        return os.CreateFileA(
            name,
            os.GENERIC_WRITE,
            0,
            null,
            os.OPEN_EXISTING,
            0,
            null,
        );
    }
};

var surface_event_bus: SurfaceEventBus = .{};

fn chromeDpiScale(chrome: *SlotChrome) f64 {
    if (chrome.slots) |slots| {
        if (slots.dpi_scale > 0.25 and slots.dpi_scale <= 8.0) return slots.dpi_scale;
    }
    const dpi_raw = os.GetDpiForSystem();
    return if (dpi_raw >= 96) @as(f64, @floatFromInt(dpi_raw)) / 96.0 else 1.0;
}

fn updateSurfaceMatrix(chrome: *SlotChrome) void {
    const sc2 = chrome.surface_swap_chain2 orelse return;
    const host = chrome.surface_host orelse chrome.surface_panel orelse return;
    if (chrome.surface_tex_w == 0 or chrome.surface_tex_h == 0) return;
    const fe = host.queryInterface(com.IFrameworkElement) catch return;
    defer fe.release();
    const actual_w = fe.ActualWidth() catch return;
    const actual_h = fe.ActualHeight() catch return;
    if (actual_w < 2.0 or actual_h < 2.0) return;
    const dpi_scale = chromeDpiScale(chrome);
    const tex_w: f64 = @floatFromInt(chrome.surface_tex_w);
    const tex_h: f64 = @floatFromInt(chrome.surface_tex_h);
    // WinUI 3 SwapChainPanel maps 1 swap-chain texel to 1 DIP before the DXGI matrix.
    // Setting s = min(actual_w / tex_w, actual_h / tex_h) scales the swap chain in DIP space
    // to fit the host exactly (when tex = actual * dpi_scale, s = 1/dpi_scale -> exact 1:1 physical pixels).
    const sx_full = actual_w / tex_w;
    const sy_full = actual_h / tex_h;
    const s_f64 = @min(sx_full, sy_full);
    const s: f32 = @floatCast(s_f64);
    const mat = d3d.DXGI_MATRIX_3X2_F{ ._11 = s, ._22 = s };
    sc2.setMatrixTransform(&mat) catch |err| {
        log.warn("tab_slot: SetMatrixTransform failed s={d:.3} err={}", .{ s, err });
        return;
    };
    chrome.surface_drawn_w = tex_w * s_f64;
    chrome.surface_drawn_h = tex_h * s_f64;
    log.info("tab_slot: SetMatrixTransform ok host={d:.0}x{d:.0} tex={}x{} dpi={d:.2} s={d:.4}", .{
        actual_w, actual_h, chrome.surface_tex_w, chrome.surface_tex_h, dpi_scale, s,
    });
}

fn notifySurfaceResize(chrome: *SlotChrome) void {
    if (chrome.surface_pid == 0) return;
    const host = chrome.surface_host orelse return;
    const fe = host.queryInterface(com.IFrameworkElement) catch return;
    defer fe.release();
    const actual_w = fe.ActualWidth() catch return;
    const actual_h = fe.ActualHeight() catch return;
    if (actual_w < 16.0 or actual_h < 16.0) return;
    const dpi_scale = chromeDpiScale(chrome);
    const phys_w: u32 = @intFromFloat(std.math.clamp(@round(actual_w * dpi_scale), 64.0, 4096.0));
    const phys_h: u32 = @intFromFloat(std.math.clamp(@round(actual_h * dpi_scale), 64.0, 4096.0));
    if (phys_w == chrome.surface_last_req_w and phys_h == chrome.surface_last_req_h) return;
    chrome.surface_last_req_w = phys_w;
    chrome.surface_last_req_h = phys_h;
    var msg_buf: [128]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "RESIZE|{d}|{d}|{d:.4}\n", .{ phys_w, phys_h, dpi_scale }) catch return;
    surface_event_bus.enqueue(chrome.surface_pid, msg, false, true);
}

fn commitSurfaceProducer(chrome: *SlotChrome, pid: u32, handle: os.HANDLE) void {
    if (chrome.surface_pid != pid) {
        chrome.surface_last_req_w = 0;
        chrome.surface_last_req_h = 0;
        chrome.surface_dragging = false;
        chrome.surface_pid = pid;
    }
    chrome.surface_handle = handle;
}

fn updateSurfaceCaption(chrome: *SlotChrome, caption_utf8: ?[]const u8) !void {
    const caption = std.mem.trim(u8, caption_utf8 orelse "", " \t");
    if (std.mem.eql(u8, caption, chrome.surface_caption_text orelse "")) return;
    const visual = chrome.surface_caption orelse return;
    const control = try visual.queryInterface(com.IContentControl);
    defer control.release();
    const element = try visual.queryInterface(com.IUIElement);
    defer element.release();
    const text = try std.heap.page_allocator.dupe(u8, caption);
    errdefer std.heap.page_allocator.free(text);
    if (caption.len == 0) {
        try element.SetVisibility(gen.Visibility.Collapsed);
        try control.SetContent(null);
    } else {
        const hstr = try winrt.hstringRuntime(std.heap.page_allocator, caption);
        defer winrt.deleteHString(hstr);
        const boxed = try util.boxString(hstr);
        defer _ = boxed.release();
        try control.SetContent(@ptrCast(boxed));
        try element.SetVisibility(gen.Visibility.Visible);
    }
    if (chrome.surface_caption_text) |previous| std.heap.page_allocator.free(previous);
    chrome.surface_caption_text = text;
}

fn copyAndPresentShared(
    chrome: *SlotChrome,
    device: *d3d.ID3D11Device,
    ctx: *d3d.ID3D11DeviceContext,
    sc: *d3d.IDXGISwapChain1,
    handle: os.HANDLE,
) bool {
    const src_tex = device.openSharedTexture2D(handle) catch |err| {
        log.warn("tab_slot: openSharedTexture2D failed handle=0x{x} err={}", .{ @intFromPtr(handle), err });
        return false;
    };
    defer src_tex.release();

    const desc = src_tex.getDesc();
    d3d.validateSharedTextureDesc(desc) catch |err| {
        log.warn("tab_slot: invalid shared texture desc {}x{} fmt={} mips={} samples={} err={}", .{
            desc.Width, desc.Height, desc.Format, desc.MipLevels, desc.SampleDesc.Count, err,
        });
        return false;
    };

    const km_opt = src_tex.queryKeyedMutex();
    defer if (km_opt) |km| km.release();
    if (km_opt) |km| {
        km.acquireSync(0, 50) catch |err| {
            log.warn("tab_slot: IDXGIKeyedMutex::AcquireSync failed err={}", .{err});
            return false;
        };
    }
    defer if (km_opt) |km| km.releaseSync(0);

    if (desc.Width != chrome.surface_tex_w or desc.Height != chrome.surface_tex_h) {
        sc.resizeBuffers(2, desc.Width, desc.Height, .B8G8R8A8_UNORM, 0) catch |err| {
            log.warn("tab_slot: ResizeBuffers {}x{} failed err={}", .{ desc.Width, desc.Height, err });
            return false;
        };
        chrome.surface_tex_w = desc.Width;
        chrome.surface_tex_h = desc.Height;
    }

    const back_buf = sc.getBuffer(0) catch return false;
    defer back_buf.release();
    ctx.copyResource(@ptrCast(back_buf), @ptrCast(src_tex));
    // Apply matrix BEFORE Present so the transform takes effect on this frame.
    updateSurfaceMatrix(chrome);
    sc.present(0, 0) catch return false;
    return true;
}

fn refreshBoundSurface(chrome: *SlotChrome, pid: u32, handle: os.HANDLE) bool {
    const device = chrome.surface_d3d_device orelse return false;
    const ctx = chrome.surface_d3d_ctx orelse return false;
    const sc = chrome.surface_swap_chain orelse return false;
    if (!copyAndPresentShared(chrome, device, ctx, sc, handle)) return false;
    if (chrome.surface_pid != pid and chrome.surface_dragging) {
        if (chrome.surface_host) |host| {
            if (host.queryInterface(com.IUIElement)) |element| {
                defer element.release();
                element.ReleasePointerCaptures() catch {};
            } else |_| {}
        }
    }
    commitSurfaceProducer(chrome, pid, handle);
    return true;
}

fn onSurfaceSizeChanged(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    if (!chrome.surface_bound) return;
    updateSurfaceMatrix(chrome);
    notifySurfaceResize(chrome);
}

fn sendSurfaceEvent(pid: u32, kind: []const u8, x_norm: f64, y_norm: f64, wheel: i32, buttons: u32) void {
    if (pid == 0) return;
    var msg_buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&msg_buf, "PTR|{s}|{d:.5}|{d:.5}|{d}|{d}\n", .{ kind, x_norm, y_norm, wheel, buttons }) catch return;
    surface_event_bus.enqueue(pid, msg, std.mem.eql(u8, kind, "move"), false);
}

const SurfaceKeyAction = enum { down, up };

fn formatSurfaceKey(buf: []u8, action: SurfaceKeyAction, vk: u32, shift: bool, ctrl: bool, alt: bool) ![]const u8 {
    const mods = @as(u3, @intFromBool(shift)) |
        (@as(u3, @intFromBool(ctrl)) << 1) |
        (@as(u3, @intFromBool(alt)) << 2);
    return std.fmt.bufPrint(buf, "KEY|{s}|{d}|{d}\n", .{ @tagName(action), vk, mods });
}

fn dispatchSurfaceKey(chrome: *SlotChrome, action: SurfaceKeyAction, args: ?*anyopaque) void {
    if (!chrome.surface_bound or chrome.surface_pid == 0) return;
    const event: *com.IKeyRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
    const vk: u32 = @bitCast(event.Key() catch return);
    const VK_SHIFT = 0x10;
    const VK_CONTROL = 0x11;
    const VK_MENU = 0x12;
    var buf: [32]u8 = undefined;
    const msg = formatSurfaceKey(&buf, action, vk, os.GetKeyState(VK_SHIFT) < 0, os.GetKeyState(VK_CONTROL) < 0, os.GetKeyState(VK_MENU) < 0) catch return;
    surface_event_bus.enqueue(chrome.surface_pid, msg, false, false);
    event.SetHandled(true) catch {};
}

fn onSurfaceKeyDown(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfaceKey(chrome, .down, args);
}

fn onSurfaceKeyUp(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfaceKey(chrome, .up, args);
}

fn dispatchSurfacePointer(chrome: *SlotChrome, kind: []const u8, args: ?*anyopaque, include_wheel: bool) void {
    if (chrome.surface_pid == 0) return;
    const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
    const host = chrome.surface_host orelse return;
    const host_ue = host.queryInterface(com.IUIElement) catch return;
    defer host_ue.release();
    const host_fe = host.queryInterface(com.IFrameworkElement) catch return;
    defer host_fe.release();
    const w = host_fe.ActualWidth() catch return;
    const h = host_fe.ActualHeight() catch return;
    if (w < 1.0 or h < 1.0) return;

    if (std.mem.eql(u8, kind, "cancel")) {
        chrome.surface_dragging = false;
        sendSurfaceEvent(chrome.surface_pid, "cancel", 0, 0, 0, 0);
        return;
    }

    const pt = ea.getCurrentPoint(@ptrCast(host_ue)) catch return;
    defer pt.release();
    const pos = pt.Position() catch return;
    var wheel: i32 = 0;
    var buttons: u32 = 0;
    if (pt.Properties()) |props| {
        defer props.release();
        if (include_wheel) wheel = props.MouseWheelDelta() catch 0;
        if (props.IsLeftButtonPressed() catch false) buttons |= 1;
        if (props.IsRightButtonPressed() catch false) buttons |= 2;
        if (props.IsMiddleButtonPressed() catch false) buttons |= 4;
    } else |_| {}

    const drawn_w = if (chrome.surface_drawn_w > 1.0) chrome.surface_drawn_w else w;
    const drawn_h = if (chrome.surface_drawn_h > 1.0) chrome.surface_drawn_h else h;
    const in_bounds = pos.X >= 0.0 and pos.Y >= 0.0 and pos.X <= drawn_w and pos.Y <= drawn_h;

    if (std.mem.eql(u8, kind, "press")) {
        if (!in_bounds) return;
        if (chrome.surface_bound) {
            if (chrome.surface_focus) |focus| {
                _ = focus.focus(com.FocusState.Programmatic) catch false;
            }
        }
        chrome.surface_dragging = true;
        if (ea.Pointer()) |ptr| {
            defer ptr.release();
            _ = host_ue.CapturePointer(@ptrCast(ptr)) catch {};
        } else |_| {}
    } else if (std.mem.eql(u8, kind, "release")) {
        if (chrome.surface_dragging) {
            chrome.surface_dragging = false;
            if (ea.Pointer()) |ptr| {
                defer ptr.release();
                host_ue.ReleasePointerCapture(@ptrCast(ptr)) catch {};
            } else |_| {}
        } else if (!in_bounds) {
            return;
        }
    } else if (!chrome.surface_dragging and !in_bounds) {
        return;
    }

    const xn = std.math.clamp(pos.X / drawn_w, 0.0, 1.0);
    const yn = std.math.clamp(pos.Y / drawn_h, 0.0, 1.0);
    sendSurfaceEvent(chrome.surface_pid, kind, xn, yn, wheel, buttons);
    ea.SetHandled(true) catch {};
}

fn onSurfacePointerPressed(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfacePointer(chrome, "press", args, false);
}
fn onSurfacePointerMoved(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfacePointer(chrome, "move", args, false);
}
fn onSurfacePointerReleased(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfacePointer(chrome, "release", args, false);
}
fn onSurfacePointerWheel(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfacePointer(chrome, "wheel", args, true);
}
fn onSurfacePointerCanceled(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    dispatchSurfacePointer(chrome, "cancel", args, false);
}

fn onWebGotFocus(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    chrome.web_focused = true;
    log.info("tab_slot: web preview edge={s} got keyboard focus", .{chrome.edge.name()});
}

fn onWebLostFocus(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    chrome.web_focused = false;
    log.info("tab_slot: web preview edge={s} lost keyboard focus", .{chrome.edge.name()});
}

fn onSurfaceLoaded(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    if (chrome.surface_bound) return;
    const native = chrome.surface_native orelse return;
    const handle = chrome.surface_handle orelse return;

    const feature_levels = [_]d3d.D3D_FEATURE_LEVEL{.@"11_0"};
    var device_opt: ?*d3d.ID3D11Device = null;
    var ctx_opt: ?*d3d.ID3D11DeviceContext = null;
    var fl: d3d.D3D_FEATURE_LEVEL = .@"11_0";
    const dev_hr = d3d.D3D11CreateDevice(
        null,
        .HARDWARE,
        null,
        d3d.D3D11_CREATE_DEVICE_BGRA_SUPPORT,
        &feature_levels,
        feature_levels.len,
        d3d.D3D11_SDK_VERSION,
        &device_opt,
        &fl,
        &ctx_opt,
    );
    if (dev_hr < 0 or device_opt == null or ctx_opt == null) {
        log.warn("tab_slot: D3D11CreateDevice failed hr=0x{x:0>8}", .{@as(u32, @bitCast(dev_hr))});
        return;
    }
    const device = device_opt.?;
    const ctx = ctx_opt.?;
    errdefer {
        ctx.release();
        device.release();
    }

    const src_tex = device.openSharedTexture2D(handle) catch |err| {
        log.warn("tab_slot: openSharedTexture2D failed handle=0x{x} err={}", .{ @intFromPtr(handle), err });
        ctx.release();
        device.release();
        return;
    };
    defer src_tex.release();

    const tex_desc = src_tex.getDesc();
    d3d.validateSharedTextureDesc(tex_desc) catch |err| {
        log.warn("tab_slot: invalid shared texture desc {}x{} fmt={} err={}", .{
            tex_desc.Width, tex_desc.Height, tex_desc.Format, err,
        });
        ctx.release();
        device.release();
        return;
    };
    const w = tex_desc.Width;
    const h = tex_desc.Height;

    var factory_raw: ?*anyopaque = null;
    const f_hr = d3d.CreateDXGIFactory1(&d3d.IDXGIFactory2.IID, &factory_raw);
    if (f_hr < 0 or factory_raw == null) {
        log.warn("tab_slot: CreateDXGIFactory1 failed hr=0x{x:0>8}", .{@as(u32, @bitCast(f_hr))});
        ctx.release();
        device.release();
        return;
    }
    const factory: *d3d.IDXGIFactory2 = @ptrCast(@alignCast(factory_raw.?));
    defer factory.release();

    const sc_desc = d3d.DXGI_SWAP_CHAIN_DESC1{
        .Width = w,
        .Height = h,
        .Format = .B8G8R8A8_UNORM,
        .Stereo = 0,
        .SampleDesc = .{ .Count = 1, .Quality = 0 },
        .BufferUsage = d3d.DXGI_USAGE_RENDER_TARGET_OUTPUT,
        .BufferCount = 2,
        .Scaling = .STRETCH,
        .SwapEffect = .FLIP_SEQUENTIAL,
        .AlphaMode = .PREMULTIPLIED,
        .Flags = 0,
    };
    const sc = factory.createSwapChainForComposition(@ptrCast(device), &sc_desc) catch |err| {
        log.warn("tab_slot: CreateSwapChainForComposition failed {}x{} err={}", .{ w, h, err });
        ctx.release();
        device.release();
        return;
    };
    const sc2 = sc.querySwapChain2() catch |err| {
        log.warn("tab_slot: QI(IDXGISwapChain2) failed err={}", .{err});
        sc.release();
        ctx.release();
        device.release();
        return;
    };

    chrome.surface_d3d_device = device;
    chrome.surface_d3d_ctx = ctx;
    chrome.surface_swap_chain = sc;
    chrome.surface_swap_chain2 = sc2;
    chrome.surface_tex_w = w;
    chrome.surface_tex_h = h;

    native.setSwapChain(@ptrCast(sc)) catch |err| {
        log.warn("tab_slot: ISwapChainPanelNative::SetSwapChain failed err={}", .{err});
        chrome.surface_swap_chain2 = null;
        chrome.surface_swap_chain = null;
        chrome.surface_d3d_ctx = null;
        chrome.surface_d3d_device = null;
        sc2.release();
        sc.release();
        ctx.release();
        device.release();
        return;
    };

    // Synchronize keyed mutex (if present), copy, apply matrix BEFORE present, and present.
    {
        const km_opt = src_tex.queryKeyedMutex();
        defer if (km_opt) |km| km.release();
        if (km_opt) |km| {
            km.acquireSync(0, 50) catch {};
        }
        defer if (km_opt) |km| km.releaseSync(0);

        const back_buf = sc.getBuffer(0) catch |err| {
            log.warn("tab_slot: sc.getBuffer(0) failed err={}", .{err});
            return;
        };
        defer back_buf.release();
        ctx.copyResource(@ptrCast(back_buf), @ptrCast(src_tex));
        updateSurfaceMatrix(chrome);
        sc.present(0, 0) catch |err| {
            log.warn("tab_slot: sc.present failed err={}", .{err});
            return;
        };
    }

    chrome.surface_bound = true;
    notifySurfaceResize(chrome);
    log.info("tab_slot: shared D3D11 surface bound on Loaded edge={s} size={}x{}", .{ chrome.edge.name(), w, h });
}

fn makeBrush(color: gen.Color) ?*gen.ISolidColorBrush {
    const class = winrt.hstring("Microsoft.UI.Xaml.Media.SolidColorBrush") catch return null;
    defer winrt.deleteHString(class);
    const insp = winrt.activateInstance(class) catch return null;
    defer _ = insp.release();
    const brush = insp.queryInterface(gen.ISolidColorBrush) catch return null;
    brush.SetColor(color) catch {
        brush.release();
        return null;
    };
    return brush;
}

fn setPanelBackground(panel: ?*com.IPanel, color: gen.Color) void {
    const p = panel orelse return;
    const brush = makeBrush(color) orelse return;
    defer brush.release();
    p.SetBackground(@ptrCast(brush)) catch {};
}

const CHROME_IDLE = gen.Color{ .A = 1, .R = 0, .G = 0, .B = 0 }; // transparent but hit-testable
const SURFACE_HOST_BG = gen.Color{ .A = 255, .R = 0x11, .G = 0x14, .B = 0x1C }; // opaque canvas backdrop (no desktop bleed-through)
const SPLITTER_HOVER = gen.Color{ .A = 90, .R = 0x60, .G = 0x7D, .B = 0xB0 };
const CLOSE_HOVER = gen.Color{ .A = 255, .R = 0xC4, .G = 0x2B, .B = 0x1C };

fn onSplitterPressed(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
    const splitter = chrome.splitter orelse return;
    chrome.dragging = true;
    if (splitter.queryInterface(com.IUIElement)) |ue| {
        defer ue.release();
        if (ea.Pointer()) |ptr| {
            defer ptr.release();
            _ = ue.CapturePointer(@ptrCast(ptr)) catch {};
        } else |_| {}
    } else |_| {}
    ea.SetHandled(true) catch {};
}

fn onSplitterMoved(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    if (!chrome.dragging) return;
    const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
    const slots = chrome.slots orelse return;
    const outer = slots.outer_grid orelse return;
    const outer_ue = outer.queryInterface(com.IUIElement) catch return;
    defer outer_ue.release();
    const outer_fe = outer.queryInterface(com.IFrameworkElement) catch return;
    defer outer_fe.release();
    const point = ea.getCurrentPoint(@ptrCast(outer_ue)) catch return;
    defer point.release();
    const pos = point.Position() catch return;
    const extent = switch (chrome.edge) {
        .right => computeUserSlotExtent(outer_fe.ActualWidth() catch return, pos.X),
        .bottom => computeUserSlotExtent(outer_fe.ActualHeight() catch return, pos.Y),
    } orelse return;
    slots.applyUserExtent(chrome.edge, extent);
    ea.SetHandled(true) catch {};
}

fn endSplitterDrag(chrome: *SlotChrome, args: ?*anyopaque) void {
    if (!chrome.dragging) return;
    chrome.dragging = false;
    const ea: *com.IPointerRoutedEventArgs = @ptrCast(@alignCast(args orelse return));
    if (chrome.splitter) |splitter| {
        if (splitter.queryInterface(com.IUIElement)) |ue| {
            defer ue.release();
            if (ea.Pointer()) |ptr| {
                defer ptr.release();
                ue.ReleasePointerCapture(@ptrCast(ptr)) catch {};
            } else |_| {}
        } else |_| {}
    }
    if (chrome.user_extent) |e| log.info("tab_slot: user resized edge={s} extent={d:.0}", .{ chrome.edge.name(), e });
    ea.SetHandled(true) catch {};
}

fn onSplitterReleased(chrome: *SlotChrome, _: ?*anyopaque, args: ?*anyopaque) void {
    endSplitterDrag(chrome, args);
}

fn onSplitterCaptureLost(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    chrome.dragging = false;
}

fn onSplitterEntered(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    setPanelBackground(chrome.splitter_panel, SPLITTER_HOVER);
}

fn onSplitterExited(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    if (!chrome.dragging) setPanelBackground(chrome.splitter_panel, CHROME_IDLE);
}

extern "user32" fn GetActiveWindow() callconv(.winapi) ?os.HWND;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?os.HWND;
extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) isize;
extern "gdi32" fn DeleteObject(ho: ?*anyopaque) callconv(.winapi) os.BOOL;
extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) os.BOOL;
extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;

const GdiplusStartupInput = extern struct {
    version: u32 = 1,
    debug_event_callback: ?*anyopaque = null,
    suppress_background_thread: i32 = 0,
    suppress_external_codecs: i32 = 0,
};

fn setLabelStatus(label_opt: ?*com.IContentControl, status: []const u8) void {
    const label = label_opt orelse return;
    const text = winrt.hstringRuntime(std.heap.page_allocator, status) catch return;
    defer winrt.deleteHString(text);
    const boxed = util.boxString(text) catch return;
    defer _ = boxed.release();
    label.SetContent(@ptrCast(boxed)) catch {};
}

fn clipboardOwnerHwnd() ?os.HWND {
    const hwnd = GetActiveWindow() orelse GetForegroundWindow() orelse return null;
    var pid: os.DWORD = 0;
    _ = os.GetWindowThreadProcessId(hwnd, &pid);
    return if (pid == os.GetCurrentProcessId()) hwnd else null;
}

fn copyImageToClipboard(path_utf8: []const u8) bool {
    const hwnd = clipboardOwnerHwnd();

    const mod = LoadLibraryW(std.unicode.utf8ToUtf16LeStringLiteral("gdiplus.dll")) orelse return false;
    defer _ = FreeLibrary(mod);

    const StartupFn = *const fn (*usize, *const GdiplusStartupInput, ?*anyopaque) callconv(.winapi) i32;
    const ShutdownFn = *const fn (usize) callconv(.winapi) void;
    const CreateBitmapFn = *const fn ([*:0]const u16, *?*anyopaque) callconv(.winapi) i32;
    const CreateHBitmapFn = *const fn (*anyopaque, *?*anyopaque, u32) callconv(.winapi) i32;
    const DisposeImageFn = *const fn (*anyopaque) callconv(.winapi) i32;

    const gdiplusStartup: StartupFn = @ptrCast(@alignCast(GetProcAddress(mod, "GdiplusStartup") orelse return false));
    const gdiplusShutdown: ShutdownFn = @ptrCast(@alignCast(GetProcAddress(mod, "GdiplusShutdown") orelse return false));
    const createBitmap: CreateBitmapFn = @ptrCast(@alignCast(GetProcAddress(mod, "GdipCreateBitmapFromFile") orelse return false));
    const createHBitmap: CreateHBitmapFn = @ptrCast(@alignCast(GetProcAddress(mod, "GdipCreateHBITMAPFromBitmap") orelse return false));
    const disposeImage: DisposeImageFn = @ptrCast(@alignCast(GetProcAddress(mod, "GdipDisposeImage") orelse return false));

    var token: usize = 0;
    const input = GdiplusStartupInput{};
    if (gdiplusStartup(&token, &input, null) != 0) return false;
    defer gdiplusShutdown(token);

    const allocator = std.heap.page_allocator;
    const norm = allocator.dupe(u8, path_utf8) catch return false;
    defer allocator.free(norm);
    for (norm) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    const wide = std.unicode.utf8ToUtf16LeAllocZ(allocator, norm) catch return false;
    defer allocator.free(wide);

    var gp_bmp: ?*anyopaque = null;
    if (createBitmap(wide.ptr, &gp_bmp) != 0 or gp_bmp == null) return false;
    defer _ = disposeImage(gp_bmp.?);

    var hbmp: ?*anyopaque = null;
    if (createHBitmap(gp_bmp.?, &hbmp, 0xFFFFFFFF) != 0 or hbmp == null) return false;
    var transferred = false;
    defer if (!transferred) {
        _ = DeleteObject(hbmp);
    };

    const cf_bitmap: os.UINT = 2;
    if (os.OpenClipboard(hwnd) == 0) return false;
    defer _ = os.CloseClipboard();
    if (os.EmptyClipboard() == 0) return false;
    transferred = os.SetClipboardData(cf_bitmap, hbmp) != null;
    return transferred;
}

fn openInExplorer(path_utf8: []const u8) void {
    if (std.mem.indexOfScalar(u8, path_utf8, '"') != null) {
        log.warn("tab_slot: openInExplorer rejected path containing quote", .{});
        return;
    }
    const allocator = std.heap.page_allocator;
    const norm = allocator.dupe(u8, path_utf8) catch return;
    defer allocator.free(norm);
    for (norm) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    const arg = std.fmt.allocPrint(allocator, "/select,\"{s}\"", .{norm}) catch return;
    defer allocator.free(arg);
    const arg_w = std.unicode.utf8ToUtf16LeAllocZ(allocator, arg) catch return;
    defer allocator.free(arg_w);
    const rc = ShellExecuteW(
        null,
        std.unicode.utf8ToUtf16LeStringLiteral("open"),
        std.unicode.utf8ToUtf16LeStringLiteral("explorer.exe"),
        arg_w.ptr,
        null,
        1,
    );
    if (rc <= 32) {
        log.warn("tab_slot: openInExplorer ShellExecuteW failed rc={d} path={s}", .{ rc, norm });
    }
}

fn onCopyImage(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    const img = chrome.image_utf8 orelse return;
    const copied = copyImageToClipboard(img);
    setLabelStatus(chrome.image_label, if (copied) "画像をコピーしました" else "画像コピー失敗");
}

fn onOpenFolder(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    const target = chrome.pdf_utf8 orelse chrome.image_utf8 orelse return;
    openInExplorer(target);
}

fn onCopyPdf(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    const pdf = chrome.pdf_utf8 orelse return;
    const copied = copyPdfToClipboard(pdf);
    setLabelStatus(chrome.pdf_label, if (copied) "PDFをコピーしました" else "コピー失敗");
}

fn copyPdfToClipboard(pdf: []const u8) bool {
    const hwnd = clipboardOwnerHwnd();

    const allocator = std.heap.page_allocator;
    const norm = allocator.dupe(u8, pdf) catch return false;
    defer allocator.free(norm);
    for (norm) |*ch| {
        if (ch.* == '/') ch.* = '\\';
    }
    const wide = std.unicode.utf8ToUtf16LeAlloc(allocator, norm) catch return false;
    defer allocator.free(wide);

    // CF_HDROP stores a DROPFILES header followed by a double-NUL-terminated path list.
    const cf_hdrop = 15;
    const header_size = 20;
    const size = header_size + (wide.len + 2) * 2;
    const mem = os.GlobalAlloc(os.GMEM_MOVEABLE, size) orelse return false;
    var transferred = false;
    defer if (!transferred) {
        _ = os.GlobalFree(mem);
    };
    const raw = os.GlobalLock(mem) orelse return false;
    const bytes: [*]u8 = @ptrCast(raw);
    @memset(bytes[0..size], 0);
    std.mem.writeInt(u32, bytes[0..4], header_size, .little);
    std.mem.writeInt(u32, bytes[16..20], 1, .little);
    @memcpy(bytes[header_size..][0 .. wide.len * 2], std.mem.sliceAsBytes(wide));
    _ = os.GlobalUnlock(mem);
    if (os.OpenClipboard(hwnd) == 0) return false;
    defer _ = os.CloseClipboard();
    if (os.EmptyClipboard() == 0) return false;
    transferred = os.SetClipboardData(cf_hdrop, mem) != null;
    return transferred;
}

fn onCloseTapped(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    const slots = chrome.slots orelse return;
    setPanelBackground(chrome.close_panel, CHROME_IDLE);
    slots.clearSlot(chrome.edge);
    log.info("tab_slot: closed by user edge={s}", .{chrome.edge.name()});
}

fn onCloseEntered(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    setPanelBackground(chrome.close_panel, CLOSE_HOVER);
}

fn onCloseExited(chrome: *SlotChrome, _: ?*anyopaque, _: ?*anyopaque) void {
    setPanelBackground(chrome.close_panel, CHROME_IDLE);
}

const PointerEventKind = enum { pressed, moved, released, capture_lost, entered, exited };

fn addPointerHandlerWithToken(
    ue: *com.IUIElement,
    comptime which: PointerEventKind,
    chrome: *SlotChrome,
    cb: *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void,
) !gen.EventRegistrationToken {
    const d = try ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, cb, &com.IID_PointerEventHandler);
    defer d.release();
    return switch (which) {
        .pressed => try ue.AddPointerPressed(d.comPtr()),
        .moved => try ue.AddPointerMoved(d.comPtr()),
        .released => try ue.AddPointerReleased(d.comPtr()),
        .capture_lost => try ue.AddPointerCaptureLost(d.comPtr()),
        .entered => try ue.AddPointerEntered(d.comPtr()),
        .exited => try ue.AddPointerExited(d.comPtr()),
    };
}

fn addPointerHandler(
    ue: *com.IUIElement,
    comptime which: PointerEventKind,
    chrome: *SlotChrome,
    cb: *const fn (*SlotChrome, ?*anyopaque, ?*anyopaque) void,
) !void {
    _ = try addPointerHandlerWithToken(ue, which, chrome, cb);
}

pub const SurfaceSlots = struct {
    /// Outer 2x2 Grid wrapping `surface_grid` at (0, 0), `right_slot` at (0, 1),
    /// and `bottom_slot` at (1, 0) spanning 2 columns.
    outer_grid: ?*winrt.IInspectable = null,
    right_slot: ?*winrt.IInspectable = null,
    bottom_slot: ?*winrt.IInspectable = null,
    right_col_def: ?*com.IColumnDefinition = null,
    bottom_row_def: ?*com.IRowDefinition = null,
    right_size: ?SizeSpec = null,
    bottom_size: ?SizeSpec = null,
    right_max_ratio: f64 = MAX_RATIO,
    bottom_max_ratio: f64 = MAX_RATIO,
    right_image_stack_fe: ?*com.IFrameworkElement = null,
    bottom_image_stack_fe: ?*com.IFrameworkElement = null,
    right_chrome: SlotChrome = .{ .edge = .right },
    bottom_chrome: SlotChrome = .{ .edge = .bottom },
    dpi_scale: f64 = 1.0,
    detached: bool = false,

    pub fn setDpiScale(self: *SurfaceSlots, scale: f64) void {
        if (scale <= 0.25 or scale > 8.0) return;
        const changed = @abs(self.dpi_scale - scale) > 0.001;
        self.dpi_scale = scale;
        if (changed) {
            if (self.right_chrome.surface_bound) {
                updateSurfaceMatrix(&self.right_chrome);
                notifySurfaceResize(&self.right_chrome);
            }
            if (self.bottom_chrome.surface_bound) {
                updateSurfaceMatrix(&self.bottom_chrome);
                notifySurfaceResize(&self.bottom_chrome);
            }
        }
    }

    fn chromeFor(self: *SurfaceSlots, edge: Edge) *SlotChrome {
        return switch (edge) {
            .right => &self.right_chrome,
            .bottom => &self.bottom_chrome,
        };
    }

    /// Build the splitter and close button for `edge` once and wire their
    /// handlers. Failures only cost the chrome; the preview itself still shows.
    fn ensureChrome(self: *SurfaceSlots, alloc: Allocator, xaml_reader: *com.IXamlReaderStatics, edge: Edge) void {
        const chrome = self.chromeFor(edge);
        chrome.slots = self;
        if (chrome.splitter == null) {
            if (loadTrustedXaml(alloc, xaml_reader, splitterXaml(edge))) |insp| {
                chrome.splitter = insp;
                chrome.splitter_panel = insp.queryInterface(com.IPanel) catch null;
                if (insp.queryInterface(com.IUIElement)) |ue| {
                    defer ue.release();
                    ue.SetIsTabStop(false) catch {};
                    addPointerHandler(ue, .pressed, chrome, &onSplitterPressed) catch |err| log.warn("splitter pressed handler: {}", .{err});
                    addPointerHandler(ue, .moved, chrome, &onSplitterMoved) catch |err| log.warn("splitter moved handler: {}", .{err});
                    addPointerHandler(ue, .released, chrome, &onSplitterReleased) catch |err| log.warn("splitter released handler: {}", .{err});
                    addPointerHandler(ue, .capture_lost, chrome, &onSplitterCaptureLost) catch |err| log.warn("splitter capture-lost handler: {}", .{err});
                    addPointerHandler(ue, .entered, chrome, &onSplitterEntered) catch {};
                    addPointerHandler(ue, .exited, chrome, &onSplitterExited) catch {};
                } else |_| {}
                if (insp.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetAllowFocusOnInteraction(false) catch {};
                } else |_| {}
            } else |err| log.warn("tab_slot: splitter xaml load failed edge={s} err={}", .{ edge.name(), err });
        }
        if (chrome.close == null) {
            if (loadTrustedXaml(alloc, xaml_reader, closeButtonXaml())) |insp| {
                chrome.close = insp;
                chrome.close_panel = insp.queryInterface(com.IPanel) catch null;
                if (insp.queryInterface(com.IUIElement)) |ue| {
                    defer ue.release();
                    ue.SetIsTabStop(false) catch {};
                    if (ChromeTappedDelegate.createWithIid(std.heap.page_allocator, chrome, &onCloseTapped, &com.IID_TappedEventHandler)) |d| {
                        defer d.release();
                        _ = ue.AddTapped(d.comPtr()) catch |err| log.warn("close tapped handler: {}", .{err});
                    } else |err| log.warn("close tapped delegate: {}", .{err});
                    addPointerHandler(ue, .entered, chrome, &onCloseEntered) catch {};
                    addPointerHandler(ue, .exited, chrome, &onCloseExited) catch {};
                } else |_| {}
                if (insp.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetAllowFocusOnInteraction(false) catch {};
                } else |_| {}
            } else |err| log.warn("tab_slot: close button xaml load failed edge={s} err={}", .{ edge.name(), err });
        }
    }

    /// Resize the slot to the extent the user dragged the splitter to (UI thread).
    pub fn applyUserExtent(self: *SurfaceSlots, edge: Edge, extent: f64) void {
        if (self.detached) return;
        const chrome = self.chromeFor(edge);
        chrome.user_extent = extent;
        const px: u32 = @intFromFloat(@max(1.0, extent));
        switch (edge) {
            .right => {
                if (self.right_col_def) |col| {
                    col.SetMaxWidth(extent) catch {};
                    col.SetWidth(.{ .Value = extent, .GridUnitType = com.GridUnitType.Pixel }) catch {};
                }
                if (self.right_slot) |s| {
                    if (s.queryInterface(com.IFrameworkElement)) |fe| {
                        defer fe.release();
                        fe.SetMaxWidth(extent) catch {};
                    } else |_| {}
                }
                if (self.right_image_stack_fe) |stack_fe| {
                    stack_fe.SetWidth(@max(120.0, @floor(extent - IMAGE_CONTENT_INSET_DIP))) catch {};
                }
                self.right_size = .{ .px = px };
                self.right_max_ratio = USER_MAX_RATIO;
            },
            .bottom => {
                if (self.bottom_row_def) |row| {
                    row.SetMaxHeight(extent) catch {};
                    row.SetHeight(.{ .Value = extent, .GridUnitType = com.GridUnitType.Pixel }) catch {};
                }
                if (self.bottom_slot) |s| {
                    if (s.queryInterface(com.IFrameworkElement)) |fe| {
                        defer fe.release();
                        fe.SetMaxHeight(extent) catch {};
                    } else |_| {}
                }
                self.bottom_size = .{ .px = px };
                self.bottom_max_ratio = USER_MAX_RATIO;
            },
        }
    }

    pub fn init(surface_grid: *winrt.IInspectable) !SurfaceSlots {
        var self = SurfaceSlots{};
        errdefer self.deinit();

        const grid_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.Grid");
        defer winrt.deleteHString(grid_class);

        const outer_insp = try winrt.activateInstance(grid_class);
        self.outer_grid = outer_insp;

        const outer_grid = try outer_insp.queryInterface(com.IGrid);
        defer outer_grid.release();

        // RowDefinitions: Row 0 = 1* (terminal + right slot), Row 1 = 0px (bottom slot).
        {
            const row_defs_raw = try outer_grid.RowDefinitions();
            const row_defs: *com.IVector = @ptrCast(@alignCast(row_defs_raw));
            defer row_defs.release();

            const row_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.RowDefinition");
            defer winrt.deleteHString(row_class);

            const row0_insp = try winrt.activateInstance(row_class);
            defer _ = row0_insp.release();
            const row0 = try row0_insp.queryInterface(com.IRowDefinition);
            defer row0.release();
            try row0.SetHeight(.{ .Value = 1.0, .GridUnitType = com.GridUnitType.Star });
            try row_defs.append(@ptrCast(row0_insp));

            const row1_insp = try winrt.activateInstance(row_class);
            defer _ = row1_insp.release();
            const row1 = try row1_insp.queryInterface(com.IRowDefinition);
            errdefer row1.release();
            try row1.SetHeight(.{ .Value = 0.0, .GridUnitType = com.GridUnitType.Pixel });
            try row1.SetMaxHeight(0.0);
            try row_defs.append(@ptrCast(row1_insp));
            self.bottom_row_def = row1;
        }

        // ColumnDefinitions: Col 0 = 1* (surface_grid), Col 1 = 0px (right slot).
        {
            const col_defs_raw = try outer_grid.ColumnDefinitions();
            const col_defs: *com.IVector = @ptrCast(@alignCast(col_defs_raw));
            defer col_defs.release();

            const col_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.ColumnDefinition");
            defer winrt.deleteHString(col_class);

            const col0_insp = try winrt.activateInstance(col_class);
            defer _ = col0_insp.release();
            const col0 = try col0_insp.queryInterface(com.IColumnDefinition);
            defer col0.release();
            try col0.SetWidth(.{ .Value = 1.0, .GridUnitType = com.GridUnitType.Star });
            try col_defs.append(@ptrCast(col0_insp));

            const col1_insp = try winrt.activateInstance(col_class);
            defer _ = col1_insp.release();
            const col1 = try col1_insp.queryInterface(com.IColumnDefinition);
            errdefer col1.release();
            try col1.SetWidth(.{ .Value = 0.0, .GridUnitType = com.GridUnitType.Pixel });
            try col1.SetMaxWidth(0.0);
            try col_defs.append(@ptrCast(col1_insp));
            self.right_col_def = col1;
        }

        const right_insp = try winrt.activateInstance(grid_class);
        self.right_slot = right_insp;
        configureSlotContainer(right_insp, .right);

        const bottom_insp = try winrt.activateInstance(grid_class);
        self.bottom_slot = bottom_insp;
        configureSlotContainer(bottom_insp, .bottom);

        const grid_statics = try winrt.getActivationFactory(com.IGridStatics, grid_class);
        defer grid_statics.release();

        try setGridPlacement(grid_statics, surface_grid, 0, 0, 1);
        try setGridPlacement(grid_statics, right_insp, 0, 1, 1);
        try setGridPlacement(grid_statics, bottom_insp, 1, 0, 2);

        const outer_panel = try outer_insp.queryInterface(com.IPanel);
        defer outer_panel.release();
        const children_raw = try outer_panel.Children();
        const children: *com.IVector = @ptrCast(@alignCast(children_raw));
        defer children.release();

        try children.append(@ptrCast(surface_grid));
        try children.append(@ptrCast(right_insp));
        try children.append(@ptrCast(bottom_insp));

        return self;
    }

    /// Apply a validated XAML, image, web, or external surface payload (or clear) on the UI STA thread.
    pub fn applyUpdate(
        self: *SurfaceSlots,
        alloc: Allocator,
        xaml_reader: *com.IXamlReaderStatics,
        edge: Edge,
        size: SizeSpec,
        payload: *Payload,
        avail_w_dip: f64,
        avail_h_dip: f64,
    ) !void {
        if (self.detached) return;
        const slot_insp = switch (edge) {
            .right => self.right_slot orelse return,
            .bottom => self.bottom_slot orelse return,
        };

        if (payload.* == .clear) {
            self.clearSlot(edge);
            return;
        }

        self.ensureChrome(alloc, xaml_reader, edge);
        // Fast-path: if a surface is already bound on this edge, update in-place
        // (supports both same-handle redraws and new-handle resize swaps without
        // rebuilding XAML or tearing down the existing visual on error).
        if (payload.* == .surface) {
            const surf = &payload.surface;
            const chrome = self.chromeFor(edge);
            if (chrome.surface_bound and surf.handle != null) {
                const new_handle = surf.handle.?;
                if (refreshBoundSurface(chrome, surf.pid, new_handle)) {
                    updateSurfaceCaption(chrome, surf.caption_utf8) catch |err| log.warn("tab_slot: updating surface caption failed: {}", .{err});
                    notifySurfaceResize(chrome);
                    surf.handle = null;
                    return;
                }
                // Keep existing surface intact if the incoming handle failed validation/open.
                log.warn("applyUpdate(surface): in-place refresh failed; preserving existing bound surface", .{});
                surf.handle = null;
                return;
            }
        }
        // Whatever was shown before is replaced below.
        self.chromeFor(edge).clearPdf();
        self.chromeFor(edge).releaseWeb();
        self.chromeFor(edge).releaseSurface();
        // A size the user picked by dragging the splitter wins over the
        // requested size, and may use up to USER_MAX_RATIO of the window.
        const user_extent = self.chromeFor(edge).user_extent;
        const eff_size: SizeSpec = if (user_extent) |e| .{ .px = @intFromFloat(@max(1.0, e)) } else size;

        switch (payload.*) {
            .clear => unreachable,
            .xaml => |xaml_utf8| {
                // Load XAML first: if XamlReader.Load rejects the markup, leave any
                // existing slot visual intact rather than blanking the slot.
                const hstr = try winrt.hstringRuntime(alloc, xaml_utf8);
                defer winrt.deleteHString(hstr);

                const loaded_gen = try xaml_reader.load(hstr);
                const loaded: *winrt.IInspectable = @ptrCast(@alignCast(loaded_gen));
                defer _ = loaded.release();

                const ratio = if (user_extent != null) USER_MAX_RATIO else MAX_RATIO;
                try self.attachVisual(slot_insp, loaded, null, edge, eff_size, ratio, false, avail_w_dip, avail_h_dip);
            },
            .image => |img| {
                const ratio = if (user_extent != null) USER_MAX_RATIO else MAX_IMAGE_RATIO;
                const content_w = computeImageContentWidthDipWithRatio(edge, eff_size, avail_w_dip, ratio);
                const built = try buildImageVisual(alloc, xaml_reader, edge, content_w, img, self.chromeFor(edge));
                defer _ = built.root.release();
                errdefer if (built.stack_fe) |fe| fe.release();

                try self.attachVisual(slot_insp, built.root, built.stack_fe, edge, eff_size, ratio, true, avail_w_dip, avail_h_dip);
            },
            .web => |web| {
                pinWebViewUserDataFolder();
                const frame_xaml = try buildWebFrameXaml(alloc, edge, web.url_utf8, web.caption_utf8);
                defer alloc.free(frame_xaml);
                const loaded = try loadTrustedXaml(alloc, xaml_reader, frame_xaml);
                defer _ = loaded.release();

                const ratio = if (user_extent != null) USER_MAX_RATIO else MAX_IMAGE_RATIO;
                const web_size = resolveWebSlotSize(eff_size, edge, avail_w_dip, avail_h_dip, ratio);
                try self.attachVisual(slot_insp, loaded, null, edge, web_size, ratio, true, avail_w_dip, avail_h_dip);
                self.trackWebView(loaded, edge);
            },
            .surface => |*surf| {
                const handle = surf.handle orelse return error.InvalidHandle;
                const frame_xaml = try buildSurfaceFrameXaml(alloc, edge, null);
                defer alloc.free(frame_xaml);
                const loaded = loadTrustedXaml(alloc, xaml_reader, frame_xaml) catch |err| {
                    log.warn("applyUpdate(surface): loadTrustedXaml failed: {}", .{err});
                    return err;
                };
                defer _ = loaded.release();

                const frame_fe = try loaded.queryInterface(com.IFrameworkElement);
                defer frame_fe.release();
                const caption_name = try winrt.hstring("SlotSurfaceCaption");
                defer winrt.deleteHString(caption_name);
                const caption_raw = try frame_fe.FindName(caption_name);
                const caption: *winrt.IInspectable = @ptrCast(@alignCast(caption_raw));
                defer _ = caption.release();
                const focus_name = try winrt.hstring("SlotSurfaceFocus");
                defer winrt.deleteHString(focus_name);
                const focus_raw = try frame_fe.FindName(focus_name);
                const focus_insp: *winrt.IInspectable = @ptrCast(@alignCast(focus_raw));
                defer _ = focus_insp.release();
                const host_name = try winrt.hstring("SlotSurfaceHost");
                defer winrt.deleteHString(host_name);
                const host_gen = frame_fe.FindName(host_name) catch |err| {
                    log.warn("applyUpdate(surface): FindName(SlotSurfaceHost) failed: {}", .{err});
                    return err;
                };
                const host_insp: *winrt.IInspectable = @ptrCast(@alignCast(host_gen));
                defer _ = host_insp.release();
                const host_panel = try host_insp.queryInterface(com.IPanel);
                defer host_panel.release();
                // Opaque hit-testable background on the host Grid (never on SwapChainPanel)
                // so empty areas never bleed through to the desktop and pointer/wheel events
                // on the CAD canvas are captured cleanly.
                setPanelBackground(host_panel, SURFACE_HOST_BG);

                // Activate SwapChainPanel directly via RoActivateInstance (same as Surface.zig:274)
                // instead of XamlReader.Load, which rejects SwapChainPanel in XAML Islands.
                const panel_class = try winrt.hstring("Microsoft.UI.Xaml.Controls.SwapChainPanel");
                defer winrt.deleteHString(panel_class);
                var owned_panel: ?*winrt.IInspectable = winrt.activateInstance(panel_class) catch |err| {
                    log.warn("applyUpdate(surface): activateInstance(SwapChainPanel) failed: {}", .{err});
                    return err;
                };
                errdefer if (owned_panel) |p| {
                    _ = p.release();
                };

                var owned_native: ?*com.ISwapChainPanelNative = owned_panel.?.queryInterface(com.ISwapChainPanelNative) catch |err| {
                    log.warn("applyUpdate(surface): QI(ISwapChainPanelNative) failed: {}", .{err});
                    return err;
                };
                errdefer if (owned_native) |n| n.release();

                const host_children_raw = try host_panel.Children();
                const host_children: *com.IVector = @ptrCast(@alignCast(host_children_raw));
                defer host_children.release();
                try host_children.append(@ptrCast(owned_panel.?));

                const chrome = self.chromeFor(edge);
                const panel_fe = try owned_panel.?.queryInterface(com.IFrameworkElement);
                defer panel_fe.release();

                const loaded_delegate = try ChromeRoutedDelegate.createWithIid(
                    std.heap.page_allocator,
                    chrome,
                    &onSurfaceLoaded,
                    &com.IID_RoutedEventHandler,
                );
                defer loaded_delegate.release();
                const loaded_token = try panel_fe.AddLoaded(loaded_delegate.comPtr());

                const size_delegate = try ChromeSizeChangedDelegate.createWithIid(
                    std.heap.page_allocator,
                    chrome,
                    &onSurfaceSizeChanged,
                    &com.IID_SizeChangedEventHandler,
                );
                defer size_delegate.release();
                // Register SizeChanged on host_insp (which has HorizontalAlignment=Stretch)
                // and remember which object owns the token so releaseSurface unregisters cleanly.
                var size_on_host = false;
                const size_token = if (host_insp.queryInterface(com.IFrameworkElement)) |hfe| blk: {
                    defer hfe.release();
                    size_on_host = true;
                    break :blk hfe.AddSizeChanged(size_delegate.comPtr()) catch 0;
                } else |_| panel_fe.AddSizeChanged(size_delegate.comPtr()) catch 0;

                // Register pointer/wheel/cancel/capture-lost forwarding handlers on host_insp.
                chrome.surface_focus = try focus_insp.queryInterface(com.IUIElement);
                _ = host_insp.addRef();
                chrome.surface_host = host_insp;
                _ = caption.addRef();
                chrome.surface_caption = caption;
                updateSurfaceCaption(chrome, surf.caption_utf8) catch |err| log.warn("tab_slot: setting surface caption failed: {}", .{err});
                if (host_insp.queryInterface(com.IUIElement)) |host_ue| {
                    defer host_ue.release();
                    if (ChromeKeyDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfaceKeyDown, &com.IID_KeyEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_key_tokens[0] = host_ue.AddPreviewKeyDown(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromeKeyDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfaceKeyUp, &com.IID_KeyEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_key_tokens[1] = host_ue.AddPreviewKeyUp(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfacePointerPressed, &com.IID_PointerEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_ptr_tokens[0] = host_ue.AddPointerPressed(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfacePointerMoved, &com.IID_PointerEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_ptr_tokens[1] = host_ue.AddPointerMoved(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfacePointerReleased, &com.IID_PointerEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_ptr_tokens[2] = host_ue.AddPointerReleased(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfacePointerWheel, &com.IID_PointerEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_ptr_tokens[3] = host_ue.AddPointerWheelChanged(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfacePointerCanceled, &com.IID_PointerEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_ptr_tokens[4] = host_ue.AddPointerCanceled(d.comPtr()) catch 0;
                    } else |_| {}
                    if (ChromePointerDelegate.createWithIid(std.heap.page_allocator, chrome, &onSurfacePointerCanceled, &com.IID_PointerEventHandler)) |d| {
                        defer d.release();
                        chrome.surface_ptr_tokens[5] = host_ue.AddPointerCaptureLost(d.comPtr()) catch 0;
                    } else |_| {}
                } else |_| {}

                // Transfer ownership of COM interfaces to `chrome` before attaching.
                chrome.surface_panel = owned_panel;
                chrome.surface_native = owned_native;
                chrome.surface_handle = handle;
                chrome.surface_pid = surf.pid;
                chrome.surface_loaded_token = loaded_token;
                chrome.surface_size_token = size_token;
                chrome.surface_size_on_host = size_on_host;
                chrome.surface_bound = false;
                owned_panel = null;
                owned_native = null;
                surf.handle = null;

                const ratio = if (user_extent != null) USER_MAX_RATIO else MAX_IMAGE_RATIO;
                const surf_size = resolveWebSlotSize(eff_size, edge, avail_w_dip, avail_h_dip, ratio);
                self.attachVisual(slot_insp, loaded, null, edge, surf_size, ratio, true, avail_w_dip, avail_h_dip) catch |err| {
                    log.warn("applyUpdate(surface): attachVisual failed: {}", .{err});
                    chrome.releaseSurface();
                    return err;
                };
                log.info("applyUpdate(surface): SwapChainPanel attached (loaded_bound={})", .{chrome.surface_bound});
            },
        }
    }

    fn attachVisual(
        self: *SurfaceSlots,
        slot_insp: *winrt.IInspectable,
        loaded: *winrt.IInspectable,
        image_stack_fe: ?*com.IFrameworkElement,
        edge: Edge,
        size: SizeSpec,
        max_ratio: f64,
        allow_scroll_hit_test: bool,
        avail_w_dip: f64,
        avail_h_dip: f64,
    ) !void {
        // The slot container must stay hit-testable so the splitter and close
        // button receive pointer input; it has no background, so empty areas
        // still pass clicks through. Keyboard focus stays locked out either way.
        enforceScrollableReadOnly(slot_insp);
        if (allow_scroll_hit_test) {
            // Enable native ScrollViewer mouse-wheel / Ctrl+wheel zoom / scrollbar hit-testing.
            enforceScrollableReadOnly(loaded);
        } else {
            enforceReadOnly(loaded);
        }

        // Replace children atomically on the UI thread so previous visual tree
        // refcount drops to 0 immediately.
        const panel = try slot_insp.queryInterface(com.IPanel);
        defer panel.release();
        const children_raw = try panel.Children();
        const children: *com.IVector = @ptrCast(@alignCast(children_raw));
        defer children.release();

        try children.clear();
        try children.append(@ptrCast(loaded));
        // Chrome goes after the content so it is drawn and hit-tested on top.
        const chrome = self.chromeFor(edge);
        chrome.dragging = false;
        if (chrome.splitter) |s| children.append(@ptrCast(s)) catch |err| log.warn("append splitter: {}", .{err});
        if (chrome.close) |c| children.append(@ptrCast(c)) catch |err| log.warn("append close: {}", .{err});

        switch (edge) {
            .right => {
                if (self.right_image_stack_fe) |old_fe| old_fe.release();
                self.right_image_stack_fe = image_stack_fe;
                const track = computeTrackWithRatio(size, avail_w_dip, FALLBACK_WIDTH_DIP, max_ratio);
                if (self.right_col_def) |col| {
                    col.SetMaxWidth(track.max_dip) catch {};
                    col.SetWidth(.{ .Value = track.value, .GridUnitType = track.grid_unit_type }) catch {};
                }
                if (slot_insp.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetMaxWidth(track.max_dip) catch {};
                } else |_| {}
                self.right_size = size;
                self.right_max_ratio = max_ratio;
            },
            .bottom => {
                if (self.bottom_image_stack_fe) |old_fe| old_fe.release();
                self.bottom_image_stack_fe = image_stack_fe;
                const track = computeTrackWithRatio(size, avail_h_dip, FALLBACK_HEIGHT_DIP, max_ratio);
                if (self.bottom_row_def) |row| {
                    row.SetMaxHeight(track.max_dip) catch {};
                    row.SetHeight(.{ .Value = track.value, .GridUnitType = track.grid_unit_type }) catch {};
                }
                if (slot_insp.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetMaxHeight(track.max_dip) catch {};
                } else |_| {}
                self.bottom_size = size;
                self.bottom_max_ratio = max_ratio;
            },
        }

        if (slot_insp.queryInterface(com.IUIElement)) |ui| {
            defer ui.release();
            ui.SetVisibility(gen.Visibility.Visible) catch {};
        } else |_| {}
    }

    /// Remember the WebView2 of a web preview and follow its keyboard focus,
    /// so window activation can hand the keyboard back to it. Failures only
    /// cost that convenience.
    fn trackWebView(self: *SurfaceSlots, loaded: *winrt.IInspectable, edge: Edge) void {
        const chrome = self.chromeFor(edge);
        const fe = loaded.queryInterface(com.IFrameworkElement) catch return;
        defer fe.release();
        const name = winrt.hstring("SlotWebView") catch return;
        defer winrt.deleteHString(name);
        const found = fe.FindName(name) catch |err| {
            log.warn("tab_slot: SlotWebView not found: {}", .{err});
            return;
        };
        defer _ = found.release();
        chrome.web_cdp_view = found.queryInterface(@import("web_cdp_winrt.zig").IWebView2) catch null;
        const ue = found.queryInterface(com.IUIElement) catch return;
        const got = ChromeRoutedDelegate.createWithIid(std.heap.page_allocator, chrome, &onWebGotFocus, &com.IID_RoutedEventHandler) catch {
            ue.release();
            return;
        };
        defer got.release();
        const lost = ChromeRoutedDelegate.createWithIid(std.heap.page_allocator, chrome, &onWebLostFocus, &com.IID_RoutedEventHandler) catch {
            ue.release();
            return;
        };
        defer lost.release();
        _ = ue.AddGotFocus(got.comPtr()) catch |err| log.warn("tab_slot: web GotFocus handler: {}", .{err});
        _ = ue.AddLostFocus(lost.comPtr()) catch |err| log.warn("tab_slot: web LostFocus handler: {}", .{err});
        chrome.web = ue;
        chrome.web_focused = false;
    }

    pub fn webCDPView(self: *SurfaceSlots, edge: @import("web_cdp.zig").Edge) ?*@import("web_cdp_winrt.zig").IWebView2 {
        return self.chromeFor(switch (edge) {
            .right => .right,
            .bottom => .bottom,
        }).web_cdp_view;
    }

    /// Give the keyboard to the web preview on `edge`. False when there is no
    /// web preview there or XAML refused the focus.
    pub fn focusWeb(self: *SurfaceSlots, edge: Edge) bool {
        const web = self.chromeFor(edge).web orelse return false;
        const ok = web.focus(com.FocusState.Programmatic) catch false;
        log.info("tab_slot: focus web preview edge={s} ok={}", .{ edge.name(), ok });
        return ok;
    }

    /// The web preview that had the keyboard when the window was left, if any.
    pub fn focusedWebEdge(self: *SurfaceSlots) ?Edge {
        return webFocusEdge(
            self.right_chrome.web != null,
            self.right_chrome.web_focused,
            self.bottom_chrome.web != null,
            self.bottom_chrome.web_focused,
        );
    }

    /// On window activation: put the keyboard back on the web preview that had
    /// it. Returns false (caller focuses the terminal) otherwise.
    pub fn refocusWebIfFocused(self: *SurfaceSlots) bool {
        const edge = self.focusedWebEdge() orelse return false;
        return self.focusWeb(edge);
    }

    pub fn clearSlot(self: *SurfaceSlots, edge: Edge) void {
        const slot_insp = switch (edge) {
            .right => self.right_slot,
            .bottom => self.bottom_slot,
        } orelse return;
        self.chromeFor(edge).clearPdf();
        self.chromeFor(edge).releaseWeb();
        self.chromeFor(edge).releaseSurface();

        clearPanelChildren(slot_insp);
        enforceReadOnly(slot_insp);
        self.chromeFor(edge).dragging = false;

        if (slot_insp.queryInterface(com.IUIElement)) |ui| {
            defer ui.release();
            ui.SetVisibility(gen.Visibility.Collapsed) catch {};
        } else |_| {}

        switch (edge) {
            .right => {
                if (self.right_image_stack_fe) |fe| {
                    fe.release();
                    self.right_image_stack_fe = null;
                }
                if (self.right_col_def) |col| {
                    col.SetWidth(.{ .Value = 0.0, .GridUnitType = com.GridUnitType.Pixel }) catch {};
                    col.SetMaxWidth(0.0) catch {};
                }
                if (slot_insp.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetMaxWidth(0.0) catch {};
                } else |_| {}
                self.right_size = null;
                self.right_max_ratio = MAX_RATIO;
            },
            .bottom => {
                if (self.bottom_image_stack_fe) |fe| {
                    fe.release();
                    self.bottom_image_stack_fe = null;
                }
                if (self.bottom_row_def) |row| {
                    row.SetHeight(.{ .Value = 0.0, .GridUnitType = com.GridUnitType.Pixel }) catch {};
                    row.SetMaxHeight(0.0) catch {};
                }
                if (slot_insp.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetMaxHeight(0.0) catch {};
                } else |_| {}
                self.bottom_size = null;
                self.bottom_max_ratio = MAX_RATIO;
            },
        }
    }

    /// Re-apply the active ratio cap (40% XAML / 55% image) when the host window is resized.
    pub fn updateMaxBounds(self: *SurfaceSlots, avail_w_dip: f64, avail_h_dip: f64) void {
        if (self.detached) return;
        if (self.right_size) |sz| {
            const track = computeTrackWithRatio(sz, avail_w_dip, FALLBACK_WIDTH_DIP, self.right_max_ratio);
            if (self.right_col_def) |col| {
                col.SetMaxWidth(track.max_dip) catch {};
                col.SetWidth(.{ .Value = track.value, .GridUnitType = track.grid_unit_type }) catch {};
            }
            if (self.right_slot) |s| {
                if (s.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetMaxWidth(track.max_dip) catch {};
                } else |_| {}
            }
            if (self.right_image_stack_fe) |stack_fe| {
                stack_fe.SetWidth(computeImageContentWidthDipWithRatio(.right, sz, avail_w_dip, self.right_max_ratio)) catch {};
            }
        }
        if (self.bottom_size) |sz| {
            const track = computeTrackWithRatio(sz, avail_h_dip, FALLBACK_HEIGHT_DIP, self.bottom_max_ratio);
            if (self.bottom_row_def) |row| {
                row.SetMaxHeight(track.max_dip) catch {};
                row.SetHeight(.{ .Value = track.value, .GridUnitType = track.grid_unit_type }) catch {};
            }
            if (self.bottom_slot) |s| {
                if (s.queryInterface(com.IFrameworkElement)) |fe| {
                    defer fe.release();
                    fe.SetMaxHeight(track.max_dip) catch {};
                } else |_| {}
            }
            if (self.bottom_image_stack_fe) |stack_fe| {
                stack_fe.SetWidth(computeImageContentWidthDipWithRatio(.bottom, sz, avail_w_dip, self.bottom_max_ratio)) catch {};
            }
        }
    }

    /// Detach all slot children and unlink outer_grid children on the UI STA thread
    /// before off-thread `Surface.deinit()` runs (prevents `RPC_E_WRONG_THREAD`).
    /// Idempotent.
    pub fn detachOnUiThread(self: *SurfaceSlots) void {
        if (self.detached) return;
        self.detached = true;
        self.clearSlot(.right);
        self.clearSlot(.bottom);
        if (self.outer_grid) |og| {
            clearPanelChildren(og);
        }
    }

    /// Release all COM references. Safe to call after `detachOnUiThread()`.
    pub fn deinit(self: *SurfaceSlots) void {
        self.right_chrome.deinit();
        self.bottom_chrome.deinit();
        if (self.right_image_stack_fe) |fe| {
            fe.release();
            self.right_image_stack_fe = null;
        }
        if (self.bottom_image_stack_fe) |fe| {
            fe.release();
            self.bottom_image_stack_fe = null;
        }
        if (self.right_slot) |s| {
            _ = s.release();
            self.right_slot = null;
        }
        if (self.bottom_slot) |s| {
            _ = s.release();
            self.bottom_slot = null;
        }
        if (self.right_col_def) |c| {
            c.release();
            self.right_col_def = null;
        }
        if (self.bottom_row_def) |r| {
            r.release();
            self.bottom_row_def = null;
        }
        if (self.outer_grid) |og| {
            _ = og.release();
            self.outer_grid = null;
        }
        self.right_size = null;
        self.bottom_size = null;
    }
};

const BuiltImageVisual = struct {
    root: *winrt.IInspectable,
    stack_fe: ?*com.IFrameworkElement,
};

fn buildImageVisual(
    alloc: Allocator,
    xaml_reader: *com.IXamlReaderStatics,
    edge: Edge,
    content_width_dip: f64,
    img: ImagePayload,
    chrome: *SlotChrome,
) !BuiltImageVisual {
    if (img.paths_utf8.len == 0) return error.EmptyImagePath;

    // Build trusted ScrollViewer + StackPanel frame XAML (no untrusted URI in XAML markup) and load it.
    const frame_xaml = try buildImageFrameXaml(alloc, edge, img.paths_utf8.len, content_width_dip, img.caption_utf8);
    defer alloc.free(frame_xaml);

    const pdf_btn_xaml = if (img.pdf_utf8 != null)
        "<Border x:Name=\"SlotCopyPdf\" Background=\"#2A3347\" Padding=\"10,7\" CornerRadius=\"4\" Margin=\"6,0,0,0\">" ++
            "<ContentControl x:Name=\"SlotCopyPdfLabel\" Foreground=\"White\" Content=\"PDFをコピー\"/></Border>"
    else
        "";
    const with_button = try std.fmt.allocPrint(
        alloc,
        "<Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" xmlns:x=\"http://schemas.microsoft.com/winfx/2006/xaml\">" ++
            "<Grid.RowDefinitions><RowDefinition Height=\"*\"/><RowDefinition Height=\"Auto\"/></Grid.RowDefinitions>" ++
            "{s}<StackPanel Grid.Row=\"1\" Orientation=\"Horizontal\" Background=\"#1C2230\" Padding=\"8,6\">" ++
            "<Border x:Name=\"SlotCopyImage\" Background=\"#2A3347\" Padding=\"10,7\" CornerRadius=\"4\">" ++
            "<ContentControl x:Name=\"SlotCopyImageLabel\" Foreground=\"White\" Content=\"画像をコピー\"/></Border>" ++
            "<Border x:Name=\"SlotOpenFolder\" Background=\"#2A3347\" Padding=\"10,7\" CornerRadius=\"4\" Margin=\"6,0,0,0\">" ++
            "<ContentControl Foreground=\"White\" Content=\"フォルダを開く\"/></Border>" ++
            "{s}</StackPanel></Grid>",
        .{ frame_xaml, pdf_btn_xaml },
    );
    defer alloc.free(with_button);
    const frame_hstr = try winrt.hstringRuntime(alloc, with_button);
    defer winrt.deleteHString(frame_hstr);

    const frame_gen = try xaml_reader.load(frame_hstr);
    const frame_insp: *winrt.IInspectable = @ptrCast(@alignCast(frame_gen));
    errdefer _ = frame_insp.release();

    const frame_fe = try frame_insp.queryInterface(com.IFrameworkElement);
    defer frame_fe.release();

    var stack_fe_opt: ?*com.IFrameworkElement = null;
    errdefer if (stack_fe_opt) |fe| fe.release();
    if (winrt.hstring("SlotImageStack")) |stack_name_hstr| {
        defer winrt.deleteHString(stack_name_hstr);
        if (frame_fe.FindName(stack_name_hstr)) |stack_gen| {
            const stack_insp: *winrt.IInspectable = @ptrCast(@alignCast(stack_gen));
            defer _ = stack_insp.release();
            stack_fe_opt = stack_insp.queryInterface(com.IFrameworkElement) catch null;
        } else |_| {}
    } else |_| {}

    const uri_class = try winrt.hstring("Windows.Foundation.Uri");
    defer winrt.deleteHString(uri_class);
    const uri_factory = try winrt.getActivationFactory(com.IUriRuntimeClassFactory, uri_class);
    defer uri_factory.release();

    const bmp_class = try winrt.hstring("Microsoft.UI.Xaml.Media.Imaging.BitmapImage");
    defer winrt.deleteHString(bmp_class);

    for (img.paths_utf8, 0..) |path_utf8, idx| {
        var name_buf: [64]u8 = undefined;
        const img_name = std.fmt.bufPrint(&name_buf, "SlotPreviewImage{d}", .{idx}) catch unreachable;
        const img_name_hstr = try winrt.hstringRuntime(alloc, img_name);
        defer winrt.deleteHString(img_name_hstr);

        const img_insp_gen = try frame_fe.FindName(img_name_hstr);
        const img_insp: *winrt.IInspectable = @ptrCast(@alignCast(img_insp_gen));
        defer _ = img_insp.release();

        const image_ctrl = try img_insp.queryInterface(com.IImage);
        defer image_ctrl.release();
        image_ctrl.SetStretch(com.Stretch.Uniform) catch {};

        const file_uri = try localPathToFileUri(alloc, path_utf8);
        defer alloc.free(file_uri);

        const uri_hstr = try winrt.hstringRuntime(alloc, file_uri);
        defer winrt.deleteHString(uri_hstr);
        const uri = try uri_factory.CreateUri(uri_hstr);
        defer uri.release();

        const bmp_insp = try winrt.activateInstance(bmp_class);
        defer _ = bmp_insp.release();

        const bmp = try bmp_insp.queryInterface(com.IBitmapImage);
        defer bmp.release();
        bmp.SetCreateOptions(com.BitmapCreateOptions.IgnoreImageCache) catch {};
        try bmp.SetUriSource(@ptrCast(uri));

        const img_source = try bmp_insp.queryInterface(com.IImageSource);
        defer img_source.release();
        try image_ctrl.SetSource(@ptrCast(img_source));
    }

    chrome.clearPdf();
    errdefer chrome.clearPdf();
    chrome.image_utf8 = try std.heap.page_allocator.dupe(u8, img.paths_utf8[0]);
    {
        const name = try winrt.hstring("SlotCopyImage");
        defer winrt.deleteHString(name);
        const raw = try frame_fe.FindName(name);
        const item: *winrt.IInspectable = @ptrCast(@alignCast(raw));
        defer _ = item.release();
        const ui = try item.queryInterface(com.IUIElement);
        errdefer ui.release();
        const label_name = try winrt.hstring("SlotCopyImageLabel");
        defer winrt.deleteHString(label_name);
        const label_raw = try frame_fe.FindName(label_name);
        const label_insp: *winrt.IInspectable = @ptrCast(@alignCast(label_raw));
        defer _ = label_insp.release();
        const label = try label_insp.queryInterface(com.IContentControl);
        errdefer label.release();
        const tok = try addPointerHandlerWithToken(ui, .released, chrome, &onCopyImage);
        chrome.image_btn_uis[0] = ui;
        chrome.image_btn_tokens[0] = tok;
        chrome.image_label = label;
    }
    {
        const name = try winrt.hstring("SlotOpenFolder");
        defer winrt.deleteHString(name);
        const raw = try frame_fe.FindName(name);
        const item: *winrt.IInspectable = @ptrCast(@alignCast(raw));
        defer _ = item.release();
        const ui = try item.queryInterface(com.IUIElement);
        errdefer ui.release();
        const tok = try addPointerHandlerWithToken(ui, .released, chrome, &onOpenFolder);
        chrome.image_btn_uis[1] = ui;
        chrome.image_btn_tokens[1] = tok;
    }
    if (img.pdf_utf8) |pdf| {
        const name = try winrt.hstring("SlotCopyPdf");
        defer winrt.deleteHString(name);
        const raw = try frame_fe.FindName(name);
        const item: *winrt.IInspectable = @ptrCast(@alignCast(raw));
        defer _ = item.release();
        const ui = try item.queryInterface(com.IUIElement);
        errdefer ui.release();
        const label_name = try winrt.hstring("SlotCopyPdfLabel");
        defer winrt.deleteHString(label_name);
        const label_raw = try frame_fe.FindName(label_name);
        const label_insp: *winrt.IInspectable = @ptrCast(@alignCast(label_raw));
        defer _ = label_insp.release();
        const label = try label_insp.queryInterface(com.IContentControl);
        errdefer label.release();
        const pdf_dup = try std.heap.page_allocator.dupe(u8, pdf);
        errdefer std.heap.page_allocator.free(pdf_dup);
        const tok = try addPointerHandlerWithToken(ui, .released, chrome, &onCopyPdf);
        chrome.image_btn_uis[2] = ui;
        chrome.image_btn_tokens[2] = tok;
        chrome.pdf_utf8 = pdf_dup;
        chrome.pdf_label = label;
    }
    return .{ .root = frame_insp, .stack_fe = stack_fe_opt };
}

/// Load one of this file's own constant XAML strings (never user input).
fn loadTrustedXaml(alloc: Allocator, xaml_reader: *com.IXamlReaderStatics, xaml: []const u8) !*winrt.IInspectable {
    const hstr = try winrt.hstringRuntime(alloc, xaml);
    defer winrt.deleteHString(hstr);
    const loaded_gen = try xaml_reader.load(hstr);
    return @ptrCast(@alignCast(loaded_gen));
}

fn clearPanelChildren(insp: *winrt.IInspectable) void {
    const panel = insp.queryInterface(com.IPanel) catch return;
    defer panel.release();
    const children_raw = panel.Children() catch return;
    const children: *com.IVector = @ptrCast(@alignCast(children_raw));
    defer children.release();
    children.clear() catch |err| {
        log.warn("clearPanelChildren failed: {}", .{err});
    };
}

fn configureSlotContainer(slot_insp: *winrt.IInspectable, edge: Edge) void {
    enforceReadOnly(slot_insp);
    if (slot_insp.queryInterface(com.IUIElement)) |ui| {
        defer ui.release();
        ui.SetVisibility(gen.Visibility.Collapsed) catch {};
    } else |_| {}
    if (slot_insp.queryInterface(com.IFrameworkElement)) |fe| {
        defer fe.release();
        fe.SetHorizontalAlignment(com.HorizontalAlignment.Stretch) catch {};
        fe.SetVerticalAlignment(com.VerticalAlignment.Stretch) catch {};
        // Only cap the collapsible axis so the cross axis stays unconstrained
        // (+Infinity) and stretches to fill the Grid cell when shown.
        switch (edge) {
            .right => fe.SetMaxWidth(0.0) catch {},
            .bottom => fe.SetMaxHeight(0.0) catch {},
        }
    } else |_| {}
}

fn enforceReadOnly(insp: *winrt.IInspectable) void {
    if (insp.queryInterface(com.IUIElement)) |ui| {
        defer ui.release();
        ui.SetIsTabStop(false) catch {};
        ui.SetIsHitTestVisible(false) catch {};
    } else |_| {}
    if (insp.queryInterface(com.IFrameworkElement)) |fe| {
        defer fe.release();
        fe.SetAllowFocusOnInteraction(false) catch {};
    } else |_| {}
}

/// Allow mouse-wheel / scrollbar hit-testing inside the native `ScrollViewer`
/// while still keeping keyboard focus strictly on the terminal surface.
fn enforceScrollableReadOnly(insp: *winrt.IInspectable) void {
    if (insp.queryInterface(com.IUIElement)) |ui| {
        defer ui.release();
        ui.SetIsTabStop(false) catch {};
        ui.SetIsHitTestVisible(true) catch {};
    } else |_| {}
    if (insp.queryInterface(com.IFrameworkElement)) |fe| {
        defer fe.release();
        fe.SetAllowFocusOnInteraction(false) catch {};
    } else |_| {}
}

fn setGridPlacement(
    grid_statics: *com.IGridStatics,
    elem: *winrt.IInspectable,
    row: i32,
    col: i32,
    col_span: i32,
) !void {
    const fe = try elem.queryInterface(com.IFrameworkElement);
    defer fe.release();
    try grid_statics.SetRow(@ptrCast(fe), row);
    try grid_statics.SetColumn(@ptrCast(fe), col);
    try grid_statics.SetColumnSpan(@ptrCast(fe), col_span);
}

// ---------------------------------------------------------------------------
// Unit Tests (pure Zig, no WinRT runtime required)
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Edge.parse accepts right/bottom case-insensitively and rejects others" {
    try testing.expectEqual(@as(?Edge, .right), Edge.parse("right"));
    try testing.expectEqual(@as(?Edge, .right), Edge.parse("RIGHT"));
    try testing.expectEqual(@as(?Edge, .bottom), Edge.parse("bottom"));
    try testing.expectEqual(@as(?Edge, .bottom), Edge.parse(" Bottom "));
    try testing.expectEqual(@as(?Edge, null), Edge.parse("top"));
    try testing.expectEqual(@as(?Edge, null), Edge.parse("left"));
    try testing.expectEqual(@as(?Edge, null), Edge.parse(""));
}

test "SizeSpec.parse parses auto and non-negative DIP integers" {
    try testing.expectEqual(@as(?SizeSpec, .auto), SizeSpec.parse("auto"));
    try testing.expectEqual(@as(?SizeSpec, .auto), SizeSpec.parse("AUTO"));
    try testing.expectEqual(@as(?SizeSpec, .{ .px = 0 }), SizeSpec.parse("0"));
    try testing.expectEqual(@as(?SizeSpec, .{ .px = 240 }), SizeSpec.parse("240"));
    try testing.expectEqual(@as(?SizeSpec, null), SizeSpec.parse("-10"));
    try testing.expectEqual(@as(?SizeSpec, null), SizeSpec.parse("abc"));
    try testing.expectEqual(@as(?SizeSpec, null), SizeSpec.parse(""));
}

test "computeTrack enforces 40% cap for both pixel and auto specs" {
    // 1000 DIP container -> 40% cap = 400 DIP.
    const within = computeTrack(.{ .px = 240 }, 1000.0, 800.0);
    try testing.expectEqual(com.GridUnitType.Pixel, within.grid_unit_type);
    try testing.expectEqual(@as(f64, 240.0), within.value);
    try testing.expectEqual(@as(f64, 400.0), within.max_dip);

    const capped = computeTrack(.{ .px = 700 }, 1000.0, 800.0);
    try testing.expectEqual(com.GridUnitType.Pixel, capped.grid_unit_type);
    try testing.expectEqual(@as(f64, 400.0), capped.value);
    try testing.expectEqual(@as(f64, 400.0), capped.max_dip);

    const auto_t = computeTrack(.auto, 1000.0, 800.0);
    try testing.expectEqual(com.GridUnitType.Auto, auto_t.grid_unit_type);
    try testing.expectEqual(@as(f64, 400.0), auto_t.max_dip);

    const cleared = computeTrack(.{ .px = 0 }, 1000.0, 800.0);
    try testing.expectEqual(com.GridUnitType.Pixel, cleared.grid_unit_type);
    try testing.expectEqual(@as(f64, 0.0), cleared.value);
    try testing.expectEqual(@as(f64, 0.0), cleared.max_dip);

    // Fallback when container_dip is invalid/zero.
    const fallback = computeTrack(.{ .px = 999 }, 0.0, 800.0);
    try testing.expectEqual(@as(f64, 320.0), fallback.value);
    try testing.expectEqual(@as(f64, 320.0), fallback.max_dip);
}

test "validateXaml accepts standard vector Canvas/Viewbox XAML with Microsoft xmlns" {
    const valid =
        \\<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        \\        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        \\        Background="#1E1E2E" CornerRadius="6" Padding="8">
        \\  <Viewbox Stretch="Uniform">
        \\    <Canvas Width="240" Height="320">
        \\      <Line X1="40" Y1="60" X2="190" Y2="140" Stroke="#89B4FA" StrokeThickness="2"/>
        \\      <Ellipse Canvas.Left="24" Canvas.Top="44" Width="32" Height="32" Fill="#A6E3A1"/>
        \\      <TextBlock Canvas.Left="20" Canvas.Top="12" Text="Consensus" Foreground="#CDD6F4"/>
        \\    </Canvas>
        \\  </Viewbox>
        \\</Border>
    ;
    try validateXaml(valid);
}

test "validateXaml rejects >32KiB, x:Class, event attrs, external URIs, doctype, WebView2" {
    try testing.expectError(error.EmptyXaml, validateXaml(""));
    try testing.expectError(error.NullByte, validateXaml("<Grid>\x00</Grid>"));
    try testing.expectError(error.MalformedMarkup, validateXaml("not xaml"));
    try testing.expectError(
        error.DoctypeForbidden,
        validateXaml("<!DOCTYPE x><Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\"/>"),
    );
    try testing.expectError(
        error.XClassForbidden,
        validateXaml("<Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" xmlns:x=\"http://schemas.microsoft.com/winfx/2006/xaml\" x:Class=\"Evil.Page\"/>"),
    );
    try testing.expectError(
        error.EventAttributeForbidden,
        validateXaml("<Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Loaded=\"OnLoaded\"/>"),
    );
    try testing.expectError(
        error.EventAttributeForbidden,
        validateXaml("<Button xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Click=\"OnClick\"/>"),
    );
    try testing.expectError(
        error.UriSchemeForbidden,
        validateXaml("<Image xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Source=\"https://evil.example/a.png\"/>"),
    );
    try testing.expectError(
        error.UriSchemeForbidden,
        validateXaml("<Image xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Source=\"file:///C:/Windows/win.ini\"/>"),
    );
    try testing.expectError(
        error.UriSchemeForbidden,
        validateXaml("<Image xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Source=\"ht\ttp://evil.example/a.png\"/>"),
    );
    try testing.expectError(
        error.UriSchemeForbidden,
        validateXaml("<Grid xmlns=\"http://evil.example/ns\"/>"),
    );
    try testing.expectError(
        error.ForbiddenElement,
        validateXaml("<WebView2 xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\"/>"),
    );

    const oversized = try testing.allocator.alloc(u8, MAX_XAML_BYTES + 1);
    defer testing.allocator.free(oversized);
    @memset(oversized, ' ');
    oversized[0] = '<';
    oversized[oversized.len - 1] = '>';
    try testing.expectError(error.TooLarge, validateXaml(oversized));
}

test "parseRequest handles base64 XAML and clear variants" {
    const xaml = "<Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\"/>";
    const enc_len = std.base64.standard.Encoder.calcSize(xaml.len);
    const enc = try testing.allocator.alloc(u8, enc_len);
    defer testing.allocator.free(enc);
    _ = std.base64.standard.Encoder.encode(enc, xaml);

    const req = try std.fmt.allocPrint(testing.allocator, "SET_TAB_SLOT|id=t_001|right|240|{s}", .{enc});
    defer testing.allocator.free(req);

    var parsed = try parseRequest(testing.allocator, req);
    defer parsed.deinit(testing.allocator);
    try testing.expectEqualStrings("id=t_001", parsed.tab_selector);
    try testing.expectEqual(Edge.right, parsed.edge);
    try testing.expectEqual(SizeSpec{ .px = 240 }, parsed.size);
    try testing.expectEqualStrings(xaml, parsed.xaml_utf8.?);

    // Clear command.
    var cleared = try parseRequest(testing.allocator, "SET_TAB_SLOT|0|bottom|0|clear");
    defer cleared.deinit(testing.allocator);
    try testing.expectEqual(Edge.bottom, cleared.edge);
    try testing.expect(cleared.xaml_utf8 == null);

    // Size=0 also clears even if payload is non-empty.
    var zero_clear = try parseRequest(testing.allocator, "SET_TAB_SLOT|0|right|0|anything");
    defer zero_clear.deinit(testing.allocator);
    try testing.expect(zero_clear.xaml_utf8 == null);

    // Bad edge / extra field.
    try testing.expectError(error.InvalidEdge, parseRequest(testing.allocator, "SET_TAB_SLOT|0|top|40|clear"));
    try testing.expectError(error.InvalidUsage, parseRequest(testing.allocator, "SET_TAB_SLOT|0|right|40|clear|extra"));
}

test "PendingQueue coalesces by (tab_id, edge) without leaking superseded payloads" {
    var q = PendingQueue{};
    defer q.clear(testing.allocator);

    try q.upsert(testing.allocator, 1, .right, .{ .px = 200 }, .{ .xaml = try testing.allocator.dupe(u8, "<Grid/>") });
    try q.upsert(testing.allocator, 1, .right, .{ .px = 260 }, .{ .xaml = try testing.allocator.dupe(u8, "<Border/>") });
    var paths_a = try testing.allocator.alloc([]u8, 1);
    paths_a[0] = try testing.allocator.dupe(u8, "C:\\tmp\\a.png");
    try q.upsert(testing.allocator, 1, .bottom, .{ .px = 80 }, .{ .image = .{
        .paths_utf8 = paths_a,
        .caption_utf8 = try testing.allocator.dupe(u8, "first"),
    } });
    // Overwrite bottom image with a multi-page image; old paths & caption must be freed cleanly.
    var paths_b = try testing.allocator.alloc([]u8, 2);
    paths_b[0] = try testing.allocator.dupe(u8, "C:\\tmp\\b1.png");
    paths_b[1] = try testing.allocator.dupe(u8, "C:\\tmp\\b2.png");
    try q.upsert(testing.allocator, 1, .bottom, .{ .px = 120 }, .{ .image = .{
        .paths_utf8 = paths_b,
        .caption_utf8 = null,
    } });
    try q.upsert(testing.allocator, 2, .right, .auto, .clear);

    try testing.expectEqual(@as(usize, 3), q.len());

    var drained = q.drainTake();
    defer drained.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), q.len());
    try testing.expectEqual(@as(usize, 3), drained.items.len);

    // Entry 0 was coalesced from <Grid/> (200) -> <Border/> (260).
    try testing.expectEqual(@as(u64, 1), drained.items[0].tab_id);
    try testing.expectEqual(Edge.right, drained.items[0].edge);
    try testing.expectEqual(SizeSpec{ .px = 260 }, drained.items[0].size);
    try testing.expectEqualStrings("<Border/>", drained.items[0].payload.xaml);

    try testing.expectEqual(@as(u64, 1), drained.items[1].tab_id);
    try testing.expectEqual(Edge.bottom, drained.items[1].edge);
    try testing.expectEqual(@as(usize, 2), drained.items[1].payload.image.paths_utf8.len);
    try testing.expectEqualStrings("C:\\tmp\\b1.png", drained.items[1].payload.image.paths_utf8[0]);
    try testing.expectEqualStrings("C:\\tmp\\b2.png", drained.items[1].payload.image.paths_utf8[1]);
    try testing.expect(drained.items[1].payload.image.caption_utf8 == null);

    try testing.expectEqual(@as(u64, 2), drained.items[2].tab_id);
    try testing.expectEqual(Edge.right, drained.items[2].edge);
    try testing.expect(drained.items[2].payload == .clear);

    for (drained.items) |*entry| {
        entry.payload.deinit(testing.allocator);
    }
}

test "computeTrackWithRatio enforces 55% cap for image previews" {
    const within = computeTrackWithRatio(.{ .px = 500 }, 1000.0, 800.0, MAX_IMAGE_RATIO);
    try testing.expectEqual(@as(f64, 500.0), within.value);
    try testing.expectEqual(@as(f64, 550.0), within.max_dip);

    const capped = computeTrackWithRatio(.{ .px = 900 }, 1000.0, 800.0, MAX_IMAGE_RATIO);
    try testing.expectEqual(@as(f64, 550.0), capped.value);
    try testing.expectEqual(@as(f64, 550.0), capped.max_dip);
}

test "validateImagePath accepts local image files and rejects URIs, UNC, traversal, non-images" {
    try validateImagePath("C:\\work\\demo\\page_1.png");
    try validateImagePath("D:/work/下江津橋/規制図 1.JPG");
    try validateImagePath("E:\\img\\photo.jpeg");
    try validateImagePath("C:\\tmp\\out.bmp");
    try validateImagePath("C:\\tmp\\out.WebP");

    try testing.expectError(error.EmptyImagePath, validateImagePath(""));
    try testing.expectError(error.NullByte, validateImagePath("C:\\a\x00.png"));
    try testing.expectError(error.ControlCharForbidden, validateImagePath("C:\\a\n.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("http://example.com/a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("https://example.com/a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("file:///C:/a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("\\\\server\\share\\a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("//server/share/a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("\\\\?\\C:\\a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("relative\\a.png"));
    try testing.expectError(error.ImagePathNotLocal, validateImagePath("C:\\a.png:ads"));
    try testing.expectError(error.ImageTraversalForbidden, validateImagePath("C:\\tmp\\..\\secret\\a.png"));
    try testing.expectError(error.UnsupportedImageExtension, validateImagePath("C:\\tmp\\doc.pdf"));
    try testing.expectError(error.UnsupportedImageExtension, validateImagePath("C:\\tmp\\vec.svg"));
    try testing.expectError(error.UnsupportedImageExtension, validateImagePath("C:\\tmp\\run.exe"));
    try testing.expectError(error.UnsupportedImageExtension, validateImagePath("C:\\tmp\\noext"));
}

test "parseImageRequest parses base64 path, optional caption, and clear variants" {
    const path = "C:\\work\\demo\\page_1.png";
    const cap = "下江津橋 <規制図> & \"p.1\"";
    var path_b64: [128]u8 = undefined;
    var cap_b64: [128]u8 = undefined;
    const p_enc = std.base64.standard.Encoder.encode(&path_b64, path);
    const c_enc = std.base64.standard.Encoder.encode(&cap_b64, cap);

    const req = try std.fmt.allocPrint(testing.allocator, "SET_TAB_IMAGE|id=t_001|right|560|{s}|{s}", .{ p_enc, c_enc });
    defer testing.allocator.free(req);

    var parsed = try parseImageRequest(testing.allocator, req);
    defer parsed.deinit(testing.allocator);
    try testing.expectEqualStrings("id=t_001", parsed.tab_selector);
    try testing.expectEqual(Edge.right, parsed.edge);
    try testing.expectEqual(SizeSpec{ .px = 560 }, parsed.size);
    try testing.expectEqual(@as(usize, 1), parsed.image.?.paths_utf8.len);
    try testing.expectEqualStrings(path, parsed.image.?.paths_utf8[0]);
    try testing.expectEqualStrings(cap, parsed.image.?.caption_utf8.?);

    // Multi-page newline-separated paths (backward-compatible single field).
    const multi_paths = "C:\\work\\p1.png\nC:\\work\\p2.jpg\r\nC:\\work\\p3.webp\n";
    var multi_b64: [256]u8 = undefined;
    const m_enc = std.base64.standard.Encoder.encode(&multi_b64, multi_paths);
    const req_multi = try std.fmt.allocPrint(testing.allocator, "SET_TAB_IMAGE|0|right|560|{s}", .{m_enc});
    defer testing.allocator.free(req_multi);
    var parsed_multi = try parseImageRequest(testing.allocator, req_multi);
    defer parsed_multi.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), parsed_multi.image.?.paths_utf8.len);
    try testing.expectEqualStrings("C:\\work\\p1.png", parsed_multi.image.?.paths_utf8[0]);
    try testing.expectEqualStrings("C:\\work\\p2.jpg", parsed_multi.image.?.paths_utf8[1]);
    try testing.expectEqualStrings("C:\\work\\p3.webp", parsed_multi.image.?.paths_utf8[2]);

    // Reject if ANY line in a multi-page list is invalid (URI / UNC / non-image).
    const poisoned = "C:\\work\\p1.png\nhttps://evil.example/p2.png";
    var pois_b64: [256]u8 = undefined;
    const pois_enc = std.base64.standard.Encoder.encode(&pois_b64, poisoned);
    const req_pois = try std.fmt.allocPrint(testing.allocator, "SET_TAB_IMAGE|0|right|560|{s}", .{pois_enc});
    defer testing.allocator.free(req_pois);
    try testing.expectError(error.ImagePathNotLocal, parseImageRequest(testing.allocator, req_pois));

    // Reject > MAX_IMAGE_PAGES (21 lines).
    var many = std.ArrayListUnmanaged(u8){};
    defer many.deinit(testing.allocator);
    for (0..MAX_IMAGE_PAGES + 1) |k| {
        if (k > 0) try many.append(testing.allocator, '\n');
        try many.writer(testing.allocator).print("C:\\work\\p{d}.png", .{k});
    }
    const many_b64 = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(many.items.len));
    defer testing.allocator.free(many_b64);
    _ = std.base64.standard.Encoder.encode(many_b64, many.items);
    const req_many = try std.fmt.allocPrint(testing.allocator, "SET_TAB_IMAGE|0|right|560|{s}", .{many_b64});
    defer testing.allocator.free(req_many);
    try testing.expectError(error.TooManyImagePages, parseImageRequest(testing.allocator, req_many));

    // Without caption (5 fields).
    const req_nocap = try std.fmt.allocPrint(testing.allocator, "SET_TAB_IMAGE|0|bottom|auto|{s}", .{p_enc});
    defer testing.allocator.free(req_nocap);
    var parsed_nocap = try parseImageRequest(testing.allocator, req_nocap);
    defer parsed_nocap.deinit(testing.allocator);
    try testing.expectEqual(Edge.bottom, parsed_nocap.edge);
    try testing.expectEqual(SizeSpec.auto, parsed_nocap.size);
    try testing.expect(parsed_nocap.image.?.caption_utf8 == null);

    // Clear command.
    var cleared = try parseImageRequest(testing.allocator, "SET_TAB_IMAGE|0|right|0|clear");
    defer cleared.deinit(testing.allocator);
    try testing.expect(cleared.image == null);

    // Reject extra field / bad edge.
    try testing.expectError(error.InvalidEdge, parseImageRequest(testing.allocator, "SET_TAB_IMAGE|0|top|400|clear"));
    try testing.expectError(error.InvalidImageUsage, parseImageRequest(testing.allocator, "SET_TAB_IMAGE|0|right|400|clear|a|b"));
}

test "localPathToFileUri percent-encodes spaces, symbols, and UTF-8 bytes" {
    const uri = try localPathToFileUri(testing.allocator, "C:\\work\\a b#1\\図.png");
    defer testing.allocator.free(uri);
    try testing.expectEqualStrings("file:///C:/work/a%20b%231/%E5%9B%B3.png", uri);
}

test "computeImageContentWidthDip fits slot width cleanly at 1.0x zoom" {
    // 1120 DIP window, 560 DIP requested (<= 55% = 616) -> 560 - 36 = 524 DIP.
    try testing.expectEqual(@as(f64, 524.0), computeImageContentWidthDip(.right, .{ .px = 560 }, 1120.0));
    // 1000 DIP window, 9999 DIP requested (capped to 55% = 550) -> 550 - 36 = 514 DIP.
    try testing.expectEqual(@as(f64, 514.0), computeImageContentWidthDip(.right, .{ .px = 9999 }, 1000.0));
    // Bottom slot spans full container width -> 1000 - 36 = 964 DIP.
    try testing.expectEqual(@as(f64, 964.0), computeImageContentWidthDip(.bottom, .{ .px = 240 }, 1000.0));
}

test "buildImageFrameXaml builds zoomable ScrollViewer+StackPanel for single and multi-page slots" {
    const with_cap = try buildImageFrameXaml(testing.allocator, .right, 1, 524.0, "A <B> & \"C\"");
    defer testing.allocator.free(with_cap);
    try testing.expect(std.mem.indexOf(u8, with_cap, "A &lt;B&gt; &amp; &quot;C&quot;") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "<ScrollViewer") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "VerticalScrollBarVisibility=\"Auto\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "HorizontalScrollBarVisibility=\"Auto\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "VerticalScrollMode=\"Auto\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "HorizontalScrollMode=\"Auto\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "ZoomMode=\"Enabled\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "MinZoomFactor=\"1.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "MaxZoomFactor=\"4.0\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "x:Name=\"SlotImageStack\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "Width=\"524\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "x:Name=\"SlotPreviewImage0\"") != null);
    try testing.expect(std.mem.indexOf(u8, with_cap, "Stretch=\"Uniform\"") != null);
    // Single page should not emit "1 / 1" page badge.
    try testing.expect(std.mem.indexOf(u8, with_cap, "1 / 1") == null);

    const multi = try buildImageFrameXaml(testing.allocator, .right, 4, 524.0, "県道4橋");
    defer testing.allocator.free(multi);
    try testing.expect(std.mem.indexOf(u8, multi, "x:Name=\"SlotPreviewImage0\"") != null);
    try testing.expect(std.mem.indexOf(u8, multi, "x:Name=\"SlotPreviewImage3\"") != null);
    try testing.expect(std.mem.indexOf(u8, multi, "Text=\"1 / 4\"") != null);
    try testing.expect(std.mem.indexOf(u8, multi, "Text=\"4 / 4\"") != null);

    const no_cap = try buildImageFrameXaml(testing.allocator, .bottom, 1, 900.0, null);
    defer testing.allocator.free(no_cap);
    try testing.expect(std.mem.indexOf(u8, no_cap, "<TextBlock") == null);
    try testing.expect(std.mem.indexOf(u8, no_cap, "BorderThickness=\"0,1,0,0\"") != null);
}

test "parseLabelRequest parses UTF-8 Japanese labels, clear, and rejects invalid inputs" {
    const label = "規制図";
    var b64_buf: [64]u8 = undefined;
    const enc = std.base64.standard.Encoder.encode(&b64_buf, label);
    const req = try std.fmt.allocPrint(testing.allocator, "SET_TAB_LABEL|id=t_001|{s}", .{enc});
    defer testing.allocator.free(req);

    var parsed = try parseLabelRequest(testing.allocator, req);
    defer parsed.deinit(testing.allocator);
    try testing.expectEqualStrings("id=t_001", parsed.tab_selector);
    try testing.expectEqualStrings("規制図", parsed.label_utf8.?);

    var cleared = try parseLabelRequest(testing.allocator, "SET_TAB_LABEL|0|clear");
    defer cleared.deinit(testing.allocator);
    try testing.expect(cleared.label_utf8 == null);

    // Reject control char, extra field, empty
    var ctrl_b64: [32]u8 = undefined;
    const ctrl_enc = std.base64.standard.Encoder.encode(&ctrl_b64, "bad\nlabel");
    const ctrl_req = try std.fmt.allocPrint(testing.allocator, "SET_TAB_LABEL|0|{s}", .{ctrl_enc});
    defer testing.allocator.free(ctrl_req);
    try testing.expectError(error.ControlCharForbidden, parseLabelRequest(testing.allocator, ctrl_req));
    try testing.expectError(error.InvalidLabelUsage, parseLabelRequest(testing.allocator, "SET_TAB_LABEL|0|clear|extra"));
    try testing.expectError(error.EmptyLabel, parseLabelRequest(testing.allocator, "SET_TAB_LABEL|0|"));
}

test "PendingLabelQueue coalesces by tab_id without leaking superseded labels" {
    var q = PendingLabelQueue{};
    defer q.clear(testing.allocator);

    try q.upsert(testing.allocator, 1, try testing.allocator.dupe(u8, "旧ラベル"));
    try q.upsert(testing.allocator, 1, try testing.allocator.dupe(u8, "基盤開発"));
    try q.upsert(testing.allocator, 2, null);

    try testing.expectEqual(@as(usize, 2), q.len());
    var drained = q.drainTake();
    defer drained.deinit(testing.allocator);
    try testing.expectEqualStrings("基盤開発", drained.items[0].label_utf8.?);
    try testing.expect(drained.items[1].label_utf8 == null);
    for (drained.items) |entry| {
        if (entry.label_utf8) |l| testing.allocator.free(l);
    }
}

test "computeUserSlotExtent: cartesian outer extent x pointer position stays in [min, 85%] and tracks the pointer" {
    const outers = [_]f64{ 100.0, 160.0, 188.0, 400.0, 800.0, 1280.0, 1920.0, 3840.0 };
    // Pointer positions as fractions of the outer extent, including outside the
    // grid on both sides (capture keeps delivering moves past the edges).
    const fracs = [_]f64{ -0.5, 0.0, 0.05, 0.15, 0.3, 0.5, 0.7, 0.85, 0.95, 1.0, 1.5 };
    for (outers) |outer| {
        const max_extent = @floor(outer * USER_MAX_RATIO);
        const min_extent = @min(MIN_USER_SLOT_DIP, max_extent);
        for (fracs) |f| {
            const pos = outer * f;
            const got = computeUserSlotExtent(outer, pos).?;
            try std.testing.expect(got >= min_extent);
            try std.testing.expect(got <= max_extent);
            const raw = outer - pos;
            if (raw >= min_extent and raw <= max_extent) {
                try std.testing.expectEqual(@floor(raw), got);
            }
        }
    }
}

test "computeUserSlotExtent: rejects unknown layout sizes" {
    try std.testing.expect(computeUserSlotExtent(0.0, 10.0) == null);
    try std.testing.expect(computeUserSlotExtent(-5.0, 10.0) == null);
    try std.testing.expect(computeUserSlotExtent(std.math.nan(f64), 10.0) == null);
    try std.testing.expect(computeUserSlotExtent(std.math.inf(f64), 10.0) == null);
    try std.testing.expect(computeUserSlotExtent(800.0, std.math.nan(f64)) == null);
}

test "computeImageContentWidthDipWithRatio: default ratio matches the old helper, user ratio allows wider content" {
    const edges = [_]Edge{ .right, .bottom };
    const sizes = [_]SizeSpec{ .auto, .{ .px = 300 }, .{ .px = 560 }, .{ .px = 1500 } };
    const widths = [_]f64{ 0.0, 640.0, 1280.0, 2560.0 };
    for (edges) |edge| for (sizes) |size| for (widths) |w| {
        try std.testing.expectEqual(
            computeImageContentWidthDip(edge, size, w),
            computeImageContentWidthDipWithRatio(edge, size, w, MAX_IMAGE_RATIO),
        );
        const wide = computeImageContentWidthDipWithRatio(edge, size, w, USER_MAX_RATIO);
        try std.testing.expect(wide >= computeImageContentWidthDip(edge, size, w));
        try std.testing.expect(wide >= 120.0);
    };
    // A 1500 px user width on a 2560 DIP window is no longer capped at 55%.
    try std.testing.expectEqual(@as(f64, 1500.0 - IMAGE_CONTENT_INSET_DIP), computeImageContentWidthDipWithRatio(.right, .{ .px = 1500 }, 2560.0, USER_MAX_RATIO));
}

test "slot chrome XAML is well-formed, carries automation ids, and stays out of the hit path where it should" {
    for ([_]Edge{ .right, .bottom }) |edge| {
        const x = splitterXaml(edge);
        try validateXaml(x);
        try std.testing.expect(std.mem.indexOf(u8, x, SPLITTER_AUTOMATION_ID) != null);
        try std.testing.expect(std.mem.indexOf(u8, x, "Background=\"#01000000\"") != null);
        switch (edge) {
            .right => try std.testing.expect(std.mem.indexOf(u8, x, "Width=\"8\" HorizontalAlignment=\"Left\"") != null),
            .bottom => try std.testing.expect(std.mem.indexOf(u8, x, "Height=\"8\" HorizontalAlignment=\"Stretch\" VerticalAlignment=\"Top\"") != null),
        }
    }
    const c = closeButtonXaml();
    try validateXaml(c);
    try std.testing.expect(std.mem.indexOf(u8, c, CLOSE_BUTTON_AUTOMATION_ID) != null);
    try std.testing.expect(std.mem.indexOf(u8, c, "HorizontalAlignment=\"Right\" VerticalAlignment=\"Top\"") != null);
}

test "image frame caption leaves room on the right for the close button" {
    const alloc = std.testing.allocator;
    const x = try buildImageFrameXaml(alloc, .right, 2, 500.0, "doc.pdf (2 pages)");
    defer alloc.free(x);
    try std.testing.expect(std.mem.indexOf(u8, x, "Padding=\"10,6,36,6\"") != null);
}

// ---------------------------------------------------------------------------
// Web preview (`SET_TAB_WEB`) tests
// ---------------------------------------------------------------------------

test "validateWebUrl: cartesian scheme x authority x tail accepts only http(s) with a real host" {
    const Scheme = struct { text: []const u8, ok: bool };
    const schemes = [_]Scheme{
        .{ .text = "http://", .ok = true },
        .{ .text = "https://", .ok = true },
        .{ .text = "HTTPS://", .ok = true },
        .{ .text = "HtTp://", .ok = true },
        .{ .text = "file:///", .ok = false },
        .{ .text = "javascript:", .ok = false },
        .{ .text = "data:", .ok = false },
        .{ .text = "ftp://", .ok = false },
        .{ .text = "ms-appx:///", .ok = false },
        .{ .text = "//", .ok = false },
        .{ .text = "", .ok = false },
        .{ .text = "https:", .ok = false },
    };
    const Authority = struct { text: []const u8, ok: bool };
    const authorities = [_]Authority{
        .{ .text = "example.com", .ok = true },
        .{ .text = "docs.google.com", .ok = true },
        .{ .text = "localhost:8080", .ok = true },
        .{ .text = "[::1]:443", .ok = true },
        .{ .text = "127.0.0.1", .ok = true },
        .{ .text = "", .ok = false },
        .{ .text = "user@example.com", .ok = false },
        .{ .text = "example.com:", .ok = false },
        .{ .text = "example.com:abc", .ok = false },
        .{ .text = "example.com:123456", .ok = false },
        .{ .text = ":80", .ok = false },
        .{ .text = "[::1", .ok = false },
    };
    const Tail = struct { text: []const u8, ok: bool };
    const tails = [_]Tail{
        .{ .text = "", .ok = true },
        .{ .text = "/", .ok = true },
        .{ .text = "/presentation/d/1AbC_-x/edit?usp=sharing#slide=id.p", .ok = true },
        .{ .text = "?q=%E6%97%A5&x=1", .ok = true },
        .{ .text = "/a b", .ok = false },
        .{ .text = "/\"onload", .ok = false },
        .{ .text = "/<script>", .ok = false },
        .{ .text = "/a\\b", .ok = false },
        .{ .text = "/\x01", .ok = false },
        .{ .text = "/\xE6\x97\xA5", .ok = false },
        .{ .text = "/a|b", .ok = false },
    };

    var buf: [256]u8 = undefined;
    var cases: usize = 0;
    for (schemes) |s| for (authorities) |a| for (tails) |t| {
        const url = try std.fmt.bufPrint(&buf, "{s}{s}{s}", .{ s.text, a.text, t.text });
        const expect_ok = s.ok and a.ok and t.ok;
        const got = validateWebUrl(url);
        if (expect_ok) {
            got catch |err| {
                std.debug.print("expected ok: {s} got {}\n", .{ url, err });
                return error.TestUnexpectedResult;
            };
        } else if (got) |_| {
            // A rejected scheme can still form a valid URL by accident
            // (`//` + `example.com` is not http(s) though): never accept it.
            std.debug.print("expected reject: {s}\n", .{url});
            return error.TestUnexpectedResult;
        } else |_| {}
        cases += 1;
    };
    try testing.expectEqual(schemes.len * authorities.len * tails.len, cases);
}

test "validateWebUrl: error kinds for empty, oversize, scheme, and malformed URLs" {
    try testing.expectError(error.EmptyUrl, validateWebUrl(""));
    const big = try testing.allocator.alloc(u8, MAX_WEB_URL_BYTES + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    @memcpy(big[0..8], "https://");
    try testing.expectError(error.UrlTooLarge, validateWebUrl(big));
    try testing.expectError(error.UrlSchemeNotAllowed, validateWebUrl("javascript:alert(1)"));
    try testing.expectError(error.UrlSchemeNotAllowed, validateWebUrl("file:///C:/Windows/win.ini"));
    try testing.expectError(error.UrlSchemeNotAllowed, validateWebUrl("JAVASCRIPT://example.com"));
    try testing.expectError(error.InvalidUrl, validateWebUrl("https://"));
    try testing.expectError(error.InvalidUrl, validateWebUrl("https://a b"));
    // Exactly at the size limit is fine.
    try validateWebUrl(big[0..MAX_WEB_URL_BYTES]);
}

test "webUrlSchemeLen recognises only http and https prefixes" {
    try testing.expectEqual(@as(?usize, 7), webUrlSchemeLen("http://x"));
    try testing.expectEqual(@as(?usize, 8), webUrlSchemeLen("https://x"));
    try testing.expectEqual(@as(?usize, 8), webUrlSchemeLen("HTTPS://"));
    try testing.expectEqual(@as(?usize, null), webUrlSchemeLen("http:/x"));
    try testing.expectEqual(@as(?usize, null), webUrlSchemeLen("https:"));
    try testing.expectEqual(@as(?usize, null), webUrlSchemeLen("file://x"));
    try testing.expectEqual(@as(?usize, null), webUrlSchemeLen(""));
}

test "parseWebRequest: cartesian edge x size x target x caption" {
    const edges = [_][]const u8{ "right", "bottom", "RIGHT" };
    const sizes = [_][]const u8{ "560", "auto", "0", "1" };
    const targets = [_][]const u8{ "https://example.com/", "clear", "CLEAR" };
    const captions = [_]?[]const u8{ null, "", "Slides \xE6\x97\xA5" };
    const url_b64 = "aHR0cHM6Ly9leGFtcGxlLmNvbS8="; // https://example.com/

    var cases: usize = 0;
    for (edges) |edge_s| for (sizes) |size_s| for (targets) |target| for (captions) |cap_opt| {
        const enc = std.base64.standard.Encoder;
        const target_field = if (std.ascii.eqlIgnoreCase(target, "clear")) target else url_b64;
        var cap_buf: [64]u8 = undefined;
        const req = if (cap_opt) |cap|
            try std.fmt.allocPrint(testing.allocator, "SET_TAB_WEB|0|{s}|{s}|{s}|{s}", .{ edge_s, size_s, target_field, enc.encode(&cap_buf, cap) })
        else
            try std.fmt.allocPrint(testing.allocator, "SET_TAB_WEB|0|{s}|{s}|{s}", .{ edge_s, size_s, target_field });
        defer testing.allocator.free(req);

        var parsed = try parseWebRequest(testing.allocator, req);
        defer parsed.deinit(testing.allocator);

        try testing.expectEqual(Edge.parse(edge_s).?, parsed.edge);
        try testing.expectEqualStrings("0", parsed.tab_selector);
        const expect_clear = std.ascii.eqlIgnoreCase(target, "clear") or std.mem.eql(u8, size_s, "0");
        if (expect_clear) {
            try testing.expect(parsed.web == null);
            try testing.expectEqual(SizeSpec{ .px = 0 }, parsed.size);
        } else {
            const w = parsed.web.?;
            try testing.expectEqualStrings("https://example.com/", w.url_utf8);
            try testing.expectEqual(SizeSpec.parse(size_s).?, parsed.size);
            if (cap_opt) |cap| {
                if (cap.len == 0) try testing.expect(w.caption_utf8 == null) else try testing.expectEqualStrings(cap, w.caption_utf8.?);
            } else try testing.expect(w.caption_utf8 == null);
        }
        cases += 1;
    };
    try testing.expectEqual(edges.len * sizes.len * targets.len * captions.len, cases);
}

test "parseWebRequest: rejects bad usage, edge, size, base64, schemes and captions without leaking" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidWebUsage, parseWebRequest(a, "SET_TAB_IMAGE|0|right|560|clear"));
    try testing.expectError(error.InvalidWebUsage, parseWebRequest(a, "SET_TAB_WEB|0|right"));
    try testing.expectError(error.InvalidWebUsage, parseWebRequest(a, "SET_TAB_WEB||right|560|clear"));
    try testing.expectError(error.InvalidWebUsage, parseWebRequest(a, "SET_TAB_WEB|0|right|560|clear|x|y"));
    try testing.expectError(error.InvalidEdge, parseWebRequest(a, "SET_TAB_WEB|0|left|560|clear"));
    try testing.expectError(error.InvalidSize, parseWebRequest(a, "SET_TAB_WEB|0|right|-1|clear"));
    try testing.expectError(error.EmptyUrl, parseWebRequest(a, "SET_TAB_WEB|0|right|560|"));
    try testing.expectError(error.InvalidBase64, parseWebRequest(a, "SET_TAB_WEB|0|right|560|!!!!"));

    const enc = std.base64.standard.Encoder;
    const bad_urls = [_]struct { url: []const u8, err: anyerror }{
        .{ .url = "file:///C:/x.png", .err = error.UrlSchemeNotAllowed },
        .{ .url = "javascript:alert(1)", .err = error.UrlSchemeNotAllowed },
        .{ .url = "data:text/html,hi", .err = error.UrlSchemeNotAllowed },
        .{ .url = "https://user@evil.example", .err = error.InvalidUrl },
        .{ .url = "https://a b", .err = error.InvalidUrl },
    };
    for (bad_urls) |c| {
        var b64: [128]u8 = undefined;
        const req = try std.fmt.allocPrint(a, "SET_TAB_WEB|0|right|560|{s}", .{enc.encode(&b64, c.url)});
        defer a.free(req);
        try testing.expectError(c.err, parseWebRequest(a, req));
    }

    // Caption errors after a valid URL must free the URL buffer (testing.allocator checks leaks).
    var cap_b64: [64]u8 = undefined;
    const ctrl_cap = try std.fmt.allocPrint(a, "SET_TAB_WEB|0|right|560|aHR0cHM6Ly9leGFtcGxlLmNvbS8=|{s}", .{enc.encode(&cap_b64, "a\x01b")});
    defer a.free(ctrl_cap);
    try testing.expectError(error.ControlCharForbidden, parseWebRequest(a, ctrl_cap));
    try testing.expectError(error.InvalidBase64, parseWebRequest(a, "SET_TAB_WEB|0|right|560|aHR0cHM6Ly9leGFtcGxlLmNvbS8=|@@@@"));
}

test "buildWebFrameXaml: escapes URL and caption, carries WebView2 + automation id, per edge" {
    const a = testing.allocator;
    const url = "https://example.com/a?x=1&y=2";
    const edges = [_]Edge{ .right, .bottom };
    const captions = [_]?[]const u8{ null, "", "<b>\"Q&A\"</b>" };
    for (edges) |edge| for (captions) |cap| {
        const x = try buildWebFrameXaml(a, edge, url, cap);
        defer a.free(x);
        try testing.expect(std.mem.indexOf(u8, x, "<WebView2 x:Name=\"SlotWebView\"") != null);
        try testing.expect(std.mem.indexOf(u8, x, "AutomationProperties.AutomationId=\"" ++ WEBVIEW_AUTOMATION_ID ++ "\"") != null);
        try testing.expect(std.mem.indexOf(u8, x, "Source=\"https://example.com/a?x=1&amp;y=2\"") != null);
        try testing.expect(std.mem.indexOf(u8, x, "x=1&y") == null);
        try testing.expect(std.mem.indexOf(u8, x, "<b>") == null);
        const thickness = if (edge == .right) "BorderThickness=\"1,0,0,0\"" else "BorderThickness=\"0,1,0,0\"";
        try testing.expect(std.mem.indexOf(u8, x, thickness) != null);
        // Caption row keeps room for the close button on the right.
        try testing.expect(std.mem.indexOf(u8, x, "Padding=\"10,6,36,6\"") != null);
        if (cap != null and cap.?.len > 0) {
            try testing.expect(std.mem.indexOf(u8, x, "Text=\"&lt;b&gt;&quot;Q&amp;A&quot;&lt;/b&gt;\"") != null);
        } else {
            try testing.expect(std.mem.indexOf(u8, x, "Text=\"https://example.com/a?x=1&amp;y=2\"") != null);
        }
        // Balanced element tags: every opened Border/Grid closes.
        try testing.expectEqual(std.mem.count(u8, x, "<Border "), std.mem.count(u8, x, "</Border>"));
        try testing.expectEqual(std.mem.count(u8, x, "<Grid "), std.mem.count(u8, x, "</Grid>"));
    };
    try testing.expectError(error.UrlSchemeNotAllowed, buildWebFrameXaml(a, .right, "javascript:alert(1)", null));
}

test "SET_TAB_SLOT still rejects WebView2 after web previews were added" {
    const x = try buildWebFrameXaml(testing.allocator, .right, "https://example.com/", null);
    defer testing.allocator.free(x);
    // Rejected either for the https: Source or for the WebView2 element itself.
    if (validateXaml(x)) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expect(isForbiddenElement("WebView2"));
}

test "Payload.web: kind name, 55% ratio, and PendingQueue coalescing frees superseded web payloads" {
    const a = testing.allocator;
    var q = PendingQueue{};
    defer q.clear(a);
    for (0..3) |i| {
        const url = try std.fmt.allocPrint(a, "https://example.com/{d}", .{i});
        const p: Payload = .{ .web = .{ .url_utf8 = url, .caption_utf8 = try a.dupe(u8, "cap") } };
        try testing.expectEqualStrings("web", p.kindName());
        try testing.expectEqual(MAX_IMAGE_RATIO, p.maxRatio());
        try q.upsert(a, 1, .right, .auto, p);
    }
    // Replacing a web payload with an image or clear also frees it.
    try q.upsert(a, 1, .right, .{ .px = 0 }, .clear);
    try testing.expectEqual(@as(usize, 1), q.len());
}

test "errorWireMessage covers the SET_TAB_WEB errors" {
    try testing.expectEqualStrings("ERR|empty_url\n", errorWireMessage(error.EmptyUrl));
    try testing.expectEqualStrings("ERR|url_too_large\n", errorWireMessage(error.UrlTooLarge));
    try testing.expectEqualStrings("ERR|url_scheme_not_allowed\n", errorWireMessage(error.UrlSchemeNotAllowed));
    try testing.expectEqualStrings("ERR|invalid_url\n", errorWireMessage(error.InvalidUrl));
    try testing.expectEqualStrings("ERR|webview2_runtime_missing\n", errorWireMessage(error.WebView2RuntimeMissing));
    try testing.expect(std.mem.startsWith(u8, errorWireMessage(error.InvalidWebUsage), "ERR|usage: SET_TAB_WEB|"));
}

test "isUsableBrowserVersion: empty and 0.0.0.0 mean no WebView2 Runtime" {
    const cases = [_]struct { v: []const u8, ok: bool }{
        .{ .v = "131.0.2903.70", .ok = true },
        .{ .v = " 158.0.4370.61 ", .ok = true },
        .{ .v = "", .ok = false },
        .{ .v = "  ", .ok = false },
        .{ .v = "0.0.0.0", .ok = false },
        .{ .v = "0.0.0.0\r\n", .ok = false },
    };
    for (cases) |c| try testing.expectEqual(c.ok, isUsableBrowserVersion(c.v));
}

test "webView2RuntimeOverride: missing/present force the answer, anything else detects" {
    const cases = [_]struct { v: ?[]const u8, want: ?bool }{
        .{ .v = null, .want = null },
        .{ .v = "", .want = null },
        .{ .v = "auto", .want = null },
        .{ .v = "missing", .want = false },
        .{ .v = "MISSING", .want = false },
        .{ .v = " missing\n", .want = false },
        .{ .v = "present", .want = true },
        .{ .v = "Present", .want = true },
    };
    for (cases) |c| try testing.expectEqual(c.want, webView2RuntimeOverride(c.v));
}

test "resolveWebSlotSize: auto fills the cap per edge, pixel sizes pass through" {
    const edges = [_]Edge{ .right, .bottom };
    const ratios = [_]f64{ MAX_IMAGE_RATIO, USER_MAX_RATIO };
    const dims = [_]f64{ 1000.0, 2575.0, 0.0, std.math.nan(f64) };
    var n: usize = 0;
    for (edges) |edge| for (ratios) |ratio| for (dims) |w| for (dims) |h| {
        const auto_sz = resolveWebSlotSize(.auto, edge, w, h, ratio);
        const container = if (edge == .right) w else h;
        const fallback = if (edge == .right) FALLBACK_WIDTH_DIP else FALLBACK_HEIGHT_DIP;
        const valid = if (std.math.isFinite(container) and container > 0.0) container else fallback;
        const want: u32 = @intFromFloat(@floor(valid * ratio));
        try testing.expectEqual(SizeSpec{ .px = want }, auto_sz);
        try testing.expectEqual(SizeSpec{ .px = 560 }, resolveWebSlotSize(.{ .px = 560 }, edge, w, h, ratio));
        try testing.expectEqual(SizeSpec{ .px = 0 }, resolveWebSlotSize(.{ .px = 0 }, edge, w, h, ratio));
        n += 1;
    };
    try testing.expectEqual(edges.len * ratios.len * dims.len * dims.len, n);
}

test "resolveWebViewUserDataFolder: existing value x LOCALAPPDATA forms" {
    const existings = [_]?[]const u8{ null, "", "  ", "D:\\custom\\wv2" };
    const bases = [_]?[]const u8{ null, "", " ", "C:\\U\\AppData\\Local", "C:\\U\\AppData\\Local\\", "C:/U/AppData/Local/" };
    var n: usize = 0;
    for (existings) |existing| for (bases) |base| {
        const got = try resolveWebViewUserDataFolder(testing.allocator, existing, base);
        defer if (got) |g| testing.allocator.free(g);
        const user_set = if (existing) |e| std.mem.trim(u8, e, " \t").len > 0 else false;
        const has_base = if (base) |b| std.mem.trim(u8, b, " \t\\/").len > 0 else false;
        if (user_set or !has_base) {
            try testing.expect(got == null);
        } else {
            const g = got.?;
            try testing.expect(std.mem.endsWith(u8, g, "\\ghostty-win\\webview2"));
            try testing.expect(std.mem.indexOf(u8, g, "\\\\") == null); // no doubled separator
            try testing.expect(std.mem.indexOf(u8, g, "/\\") == null);
            try testing.expect(std.mem.startsWith(u8, g, "C:"));
        }
        n += 1;
    };
    try testing.expectEqual(existings.len * bases.len, n);
}

test "FocusTarget.parse: names, case and whitespace" {
    const forms = [_][]const u8{ "{s}", " {s} ", "{s}\r\n" };
    inline for (.{ FocusTarget.right, FocusTarget.bottom, FocusTarget.terminal }) |t| {
        for (forms) |form| {
            for ([_]bool{ false, true }) |upper| {
                var name_buf: [16]u8 = undefined;
                const name = if (upper) std.ascii.upperString(&name_buf, @tagName(t)) else @tagName(t);
                const raw = try std.mem.replaceOwned(u8, testing.allocator, form, "{s}", name);
                defer testing.allocator.free(raw);
                try testing.expectEqual(@as(?FocusTarget, t), FocusTarget.parse(raw));
            }
        }
    }
    for ([_][]const u8{ "", " ", "left", "top", "web", "term", "right2" }) |bad| {
        try testing.expectEqual(@as(?FocusTarget, null), FocusTarget.parse(bad));
    }
    try testing.expectEqual(@as(?Edge, .right), FocusTarget.right.edge());
    try testing.expectEqual(@as(?Edge, .bottom), FocusTarget.bottom.edge());
    try testing.expectEqual(@as(?Edge, null), FocusTarget.terminal.edge());
}

test "parseFocusRequest: tab x target x line ending, and rejections" {
    const tabs = [_][]const u8{ "0", "3", "t_001", " 1 " };
    const targets = [_]struct { raw: []const u8, want: FocusTarget }{
        .{ .raw = "right", .want = .right },
        .{ .raw = "bottom", .want = .bottom },
        .{ .raw = "terminal", .want = .terminal },
        .{ .raw = "Terminal", .want = .terminal },
    };
    const endings = [_][]const u8{ "", "\n", "\r\n" };
    var n: usize = 0;
    for (tabs) |tab| for (targets) |t| for (endings) |end| {
        const req = try std.fmt.allocPrint(testing.allocator, "FOCUS_TAB_WEB|{s}|{s}{s}", .{ tab, t.raw, end });
        defer testing.allocator.free(req);
        const got = try parseFocusRequest(req);
        try testing.expectEqualStrings(std.mem.trim(u8, tab, " "), got.tab_selector);
        try testing.expectEqual(t.want, got.target);
        n += 1;
    };
    try testing.expectEqual(tabs.len * targets.len * endings.len, n);

    const usage = [_][]const u8{ "", "FOCUS_TAB_WEB", "FOCUS_TAB_WEB|", "FOCUS_TAB_WEB||right", "FOCUS_TAB_WEB|0", "FOCUS_TAB_WEB|0|right|x", "SET_TAB_WEB|0|right", "focus_tab_web|0|right" };
    for (usage) |req| try testing.expectError(error.InvalidFocusUsage, parseFocusRequest(req));
    for ([_][]const u8{ "FOCUS_TAB_WEB|0|left", "FOCUS_TAB_WEB|0|", "FOCUS_TAB_WEB|0|web" }) |req| {
        try testing.expectError(error.InvalidFocusTarget, parseFocusRequest(req));
    }
    try testing.expect(std.mem.startsWith(u8, errorWireMessage(error.InvalidFocusUsage), "ERR|usage: FOCUS_TAB_WEB|"));
    try testing.expectEqualStrings("ERR|invalid_focus_target\n", errorWireMessage(error.InvalidFocusTarget));
}

test "packFocusParam/unpackFocusParam round trip: tab id x target" {
    const ids = [_]u64{ 0, 1, 7, 999, 123456789, std.math.maxInt(u32) };
    var n: usize = 0;
    for (ids) |id| {
        inline for (.{ FocusTarget.right, FocusTarget.bottom, FocusTarget.terminal }) |t| {
            const back = unpackFocusParam(packFocusParam(id, t));
            try testing.expectEqual(id, back.tab_id);
            try testing.expectEqual(t, back.target);
            n += 1;
        }
    }
    try testing.expectEqual(ids.len * 3, n);
    // The unused fourth code never yields a web edge.
    try testing.expectEqual(FocusTarget.terminal, unpackFocusParam(3).target);
}

test "webFocusEdge: every has-web x focused combination" {
    var n: usize = 0;
    for ([_]bool{ false, true }) |rw| for ([_]bool{ false, true }) |rf| for ([_]bool{ false, true }) |bw| for ([_]bool{ false, true }) |bf| {
        const want: ?Edge = if (rw and rf) .right else if (bw and bf) .bottom else null;
        try testing.expectEqual(want, webFocusEdge(rw, rf, bw, bf));
        n += 1;
    };
    try testing.expectEqual(@as(usize, 16), n);
}

// ---------------------------------------------------------------------------
// External DirectComposition surface (`SET_TAB_SURFACE`) tests
// ---------------------------------------------------------------------------

test "parseSurfaceRequest: valid handles, optional caption, and clear variants" {
    const a = testing.allocator;
    const enc = std.base64.standard.Encoder;

    var cap_b64: [64]u8 = undefined;
    const cap_text = "Keysynth <Live> & \"UI\"";
    const cap_enc = enc.encode(&cap_b64, cap_text);

    // 0x-prefixed hex handle with caption.
    const req1 = try std.fmt.allocPrint(a, "SET_TAB_SURFACE|id=t_001|right|480|12345|0x1A2B|{s}", .{cap_enc});
    defer a.free(req1);
    var p1 = try parseSurfaceRequest(a, req1);
    defer p1.deinit(a);
    try testing.expectEqualStrings("id=t_001", p1.tab_selector);
    try testing.expectEqual(Edge.right, p1.edge);
    try testing.expectEqual(SizeSpec{ .px = 480 }, p1.size);
    try testing.expectEqual(@as(u32, 12345), p1.surface.?.pid);
    try testing.expectEqual(@as(usize, 0x1A2B), p1.surface.?.remote_handle);
    try testing.expectEqualStrings(cap_text, p1.surface.?.caption_utf8.?);

    // Raw hex handle without 0x prefix and without caption, auto size.
    var p2 = try parseSurfaceRequest(a, "SET_TAB_SURFACE|0|bottom|auto|42|deadBEEF");
    defer p2.deinit(a);
    try testing.expectEqualStrings("0", p2.tab_selector);
    try testing.expectEqual(Edge.bottom, p2.edge);
    try testing.expectEqual(SizeSpec.auto, p2.size);
    try testing.expectEqual(@as(u32, 42), p2.surface.?.pid);
    try testing.expectEqual(@as(usize, 0xdeadbeef), p2.surface.?.remote_handle);
    try testing.expect(p2.surface.?.caption_utf8 == null);

    // Clear variants.
    for ([_][]const u8{
        "SET_TAB_SURFACE|0|right|0|clear",
        "SET_TAB_SURFACE|0|right|480|CLEAR",
        "SET_TAB_SURFACE|0|bottom|480|none",
        "SET_TAB_SURFACE|0|right|0|1234|0x10",
    }) |raw| {
        var cleared = try parseSurfaceRequest(a, raw);
        defer cleared.deinit(a);
        try testing.expect(cleared.surface == null);
        try testing.expectEqual(SizeSpec{ .px = 0 }, cleared.size);
    }
}

test "parseSurfaceRequest: rejects malformed usage, edge, size, pid, handle, and caption" {
    const a = testing.allocator;
    try testing.expectError(error.InvalidSurfaceUsage, parseSurfaceRequest(a, "SET_TAB_WEB|0|right|480|123|0x10"));
    try testing.expectError(error.InvalidSurfaceUsage, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480"));
    try testing.expectError(error.InvalidSurfaceUsage, parseSurfaceRequest(a, "SET_TAB_SURFACE||right|480|123|0x10"));
    try testing.expectError(error.InvalidSurfaceUsage, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123"));
    try testing.expectError(error.InvalidSurfaceUsage, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123|0x10|cap|extra"));
    try testing.expectError(error.InvalidEdge, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|left|480|123|0x10"));
    try testing.expectError(error.InvalidSize, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|-5|123|0x10"));
    try testing.expectError(error.InvalidPid, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|0|0x10"));
    try testing.expectError(error.InvalidPid, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|notapid|0x10"));
    try testing.expectError(error.InvalidHandle, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123|0"));
    try testing.expectError(error.InvalidHandle, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123|0x0"));
    try testing.expectError(error.InvalidHandle, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123|0x"));
    try testing.expectError(error.InvalidHandle, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123|0xZZZ"));
    try testing.expectError(error.InvalidBase64, parseSurfaceRequest(a, "SET_TAB_SURFACE|0|right|480|123|0x10|@@@@"));

    var ctrl_b64: [32]u8 = undefined;
    const ctrl_enc = std.base64.standard.Encoder.encode(&ctrl_b64, "bad\x01cap");
    const ctrl_req = try std.fmt.allocPrint(a, "SET_TAB_SURFACE|0|right|480|123|0x10|{s}", .{ctrl_enc});
    defer a.free(ctrl_req);
    try testing.expectError(error.ControlCharForbidden, parseSurfaceRequest(a, ctrl_req));
}

test "surface producer handoff resets resize and drag state only on PID change" {
    const old_handle: os.HANDLE = @ptrFromInt(0x1000);
    const new_handle: os.HANDLE = @ptrFromInt(0x2000);
    var chrome: SlotChrome = .{
        .edge = .right,
        .surface_handle = old_handle,
        .surface_pid = 7,
        .surface_last_req_w = 800,
        .surface_last_req_h = 600,
        .surface_dragging = true,
        .surface_bound = true,
    };

    commitSurfaceProducer(&chrome, 7, new_handle);
    try testing.expectEqual(new_handle, chrome.surface_handle.?);
    try testing.expectEqual(@as(u32, 800), chrome.surface_last_req_w);
    try testing.expectEqual(@as(u32, 600), chrome.surface_last_req_h);
    try testing.expect(chrome.surface_dragging);

    // Different processes can publish the same numeric handle.
    commitSurfaceProducer(&chrome, 8, new_handle);
    try testing.expectEqual(@as(u32, 8), chrome.surface_pid);
    try testing.expectEqual(new_handle, chrome.surface_handle.?);
    try testing.expectEqual(@as(u32, 0), chrome.surface_last_req_w);
    try testing.expectEqual(@as(u32, 0), chrome.surface_last_req_h);
    try testing.expect(!chrome.surface_dragging);
    try testing.expect(chrome.surface_bound);
}

test "surface key messages encode action, decimal VK and modifier mask" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("KEY|down|65|0\n", try formatSurfaceKey(&buf, .down, 65, false, false, false));
    try testing.expectEqualStrings("KEY|up|65|1\n", try formatSurfaceKey(&buf, .up, 65, true, false, false));
    try testing.expectEqualStrings("KEY|down|66|2\n", try formatSurfaceKey(&buf, .down, 66, false, true, false));
    try testing.expectEqualStrings("KEY|up|66|4\n", try formatSurfaceKey(&buf, .up, 66, false, false, true));
    try testing.expectEqualStrings("KEY|down|255|7\n", try formatSurfaceKey(&buf, .down, 255, true, true, true));
}

test "buildSurfaceFrameXaml: creates SlotSurfaceHost without Background and escapes captions" {
    const a = testing.allocator;
    const edges = [_]Edge{ .right, .bottom };
    const captions = [_]?[]const u8{ null, "", "Keysynth <A&B>" };
    for (edges) |edge| for (captions) |cap| {
        const x = try buildSurfaceFrameXaml(a, edge, cap);
        defer a.free(x);

        const host_start = std.mem.indexOf(u8, x, "<Grid x:Name=\"SlotSurfaceHost\"") orelse return error.TestUnexpectedResult;
        const host_end = std.mem.indexOfPos(u8, x, host_start, ">") orelse return error.TestUnexpectedResult;
        const host_tag = x[host_start..host_end];
        try testing.expect(std.mem.indexOf(u8, host_tag, "AutomationProperties.AutomationId=\"" ++ SURFACE_AUTOMATION_ID ++ "\"") != null);
        try testing.expect(std.mem.indexOf(u8, host_tag, "Background") == null);
        // SwapChainPanel is activated via RoActivateInstance rather than XamlReader.Load.
        try testing.expect(std.mem.indexOf(u8, x, "<SwapChainPanel") == null);

        const thickness = if (edge == .right) "BorderThickness=\"1,0,0,0\"" else "BorderThickness=\"0,1,0,0\"";
        try testing.expect(std.mem.indexOf(u8, x, thickness) != null);

        if (cap != null and cap.?.len > 0) {
            try testing.expect(std.mem.indexOf(u8, x, "Content=\"Keysynth &lt;A&amp;B&gt;\"") != null);
            try testing.expect(std.mem.indexOf(u8, x, "Padding=\"10,6,36,6\"") != null);
        } else {
            try testing.expect(std.mem.indexOf(u8, x, "Visibility=\"Collapsed\"") != null);
        }
        try testing.expect(std.mem.indexOf(u8, x, "<Button x:Name=\"SlotSurfaceFocus\"") != null);
        try testing.expect(std.mem.indexOf(u8, x, "IsTabStop=\"True\" IsHitTestVisible=\"False\"") != null);
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, x, "</Grid>"));
        try testing.expectEqual(std.mem.count(u8, x, "<Border "), std.mem.count(u8, x, "</Border>"));
    };
}

test "Payload.surface: kind name, 55% ratio, and PendingQueue coalescing frees superseded captions" {
    const a = testing.allocator;
    var q = PendingQueue{};
    defer q.clear(a);

    const p1: Payload = .{ .surface = .{
        .handle = null,
        .pid = 1001,
        .caption_utf8 = try a.dupe(u8, "first"),
    } };
    try testing.expectEqualStrings("surface", p1.kindName());
    try testing.expectEqual(MAX_IMAGE_RATIO, p1.maxRatio());
    try q.upsert(a, 1, .right, .auto, p1);

    const p2: Payload = .{ .surface = .{
        .handle = null,
        .pid = 1002,
        .caption_utf8 = try a.dupe(u8, "second"),
    } };
    try q.upsert(a, 1, .right, .{ .px = 420 }, p2);
    try testing.expectEqual(@as(usize, 1), q.len());

    var drained = q.drainTake();
    defer drained.deinit(a);
    try testing.expectEqual(@as(usize, 1), drained.items.len);
    try testing.expectEqual(@as(u32, 1002), drained.items[0].payload.surface.pid);
    try testing.expectEqualStrings("second", drained.items[0].payload.surface.caption_utf8.?);
    drained.items[0].payload.deinit(a);
}

test "errorWireMessage covers SET_TAB_SURFACE errors" {
    try testing.expect(std.mem.startsWith(u8, errorWireMessage(error.InvalidSurfaceUsage), "ERR|usage: SET_TAB_SURFACE|"));
    try testing.expectEqualStrings("ERR|invalid_pid\n", errorWireMessage(error.InvalidPid));
    try testing.expectEqualStrings("ERR|invalid_handle\n", errorWireMessage(error.InvalidHandle));
    try testing.expectEqualStrings("ERR|open_process_failed\n", errorWireMessage(error.OpenProcessFailed));
    try testing.expectEqualStrings("ERR|duplicate_handle_failed\n", errorWireMessage(error.DuplicateHandleFailed));
}
