const std = @import("std");
const Allocator = std.mem.Allocator;

// Only extend across spaces when a separator or extension follows.
pub const drive_pattern =
    \\(?<!\w)(?i:file:///)?[A-Za-z]:[/\\][\w.~%+@/\\-]+(?: +(?=[\w.~%+@/\\ -]*[/\\.])[\w.~%+@/\\-]+)*(?<!\.)
;

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) isize;

fn target(alloc: Allocator, url: []const u8) ![:0]u16 {
    if (url.len == 0 or std.mem.indexOfScalar(u8, url, 0) != null) return error.InvalidTarget;
    // PathCreateFromUrlW treats escaped UTF-8 bytes as individual characters.
    // Decode once, only for absolute local drive URLs. Leave other schemes intact.
    const prefix = "file:///";
    if (std.ascii.startsWithIgnoreCase(url, prefix)) {
        const path = url[prefix.len..];
        if (path.len >= 3 and std.ascii.isAlphabetic(path[0]) and
            std.mem.eql(u8, path[1..3], ":/"))
        {
            const buf = try alloc.dupe(u8, path[0 .. std.mem.indexOfAny(u8, path, "?#") orelse path.len]);
            defer alloc.free(buf);
            const decoded = std.Uri.percentDecodeInPlace(buf);
            if (std.mem.indexOfScalar(u8, decoded, 0) != null) return error.InvalidTarget;
            std.mem.replaceScalar(u8, decoded, '/', '\\');
            return std.unicode.utf8ToUtf16LeAllocZ(alloc, decoded);
        }
    }
    return std.unicode.utf8ToUtf16LeAllocZ(alloc, url);
}

pub fn open(alloc: Allocator, url: []const u8) !void {
    // Shell extensions may require an STA on this dedicated worker.
    if (CoInitializeEx(null, 2) < 0) return error.ComInitializationFailed;
    defer CoUninitialize();
    const dest = try target(alloc, url);
    defer alloc.free(dest);
    const result = ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), dest.ptr, null, null, 1);
    if (result <= 32) {
        std.log.warn("ShellExecuteW failed code={d}", .{result});
        return error.ShellOpenFailed;
    }
}

test "Windows shell targets" {
    const a = std.testing.allocator;
    inline for (.{
        .{ "file:///I:/マイドライブ/a b.txt", "I:\\マイドライブ\\a b.txt" },
        .{ "file:///I:/%E6%97%A5%E6%9C%AC/a%20b.txt", "I:\\日本\\a b.txt" },
        .{ "https://example.com/日本?q=a%20b", "https://example.com/日本?q=a%20b" },
        .{ "C:\\日本 語.txt", "C:\\日本 語.txt" },
    }) |pair| {
        const actual = try target(a, pair[0]);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral(pair[1]), actual);
    }
    try std.testing.expectError(error.InvalidTarget, target(a, "a\x00b"));
    try std.testing.expectError(error.InvalidTarget, target(a, "file:///C:/a%00b"));
}

test "drive links preserve embedded spaces and stop before surrounding text" {
    const oni = @import("oniguruma");
    try oni.testing.ensureInit();
    var re = try oni.Regex.init(drive_pattern, .{}, oni.Encoding.utf8, oni.Syntax.default, null);
    defer re.deinit();
    inline for (.{ "file:///I:/マイドライブ/作業 資料/a b.txt", "C:\\日本 語.txt", "file:///I:/a%20b.txt" }) |link| {
        const line = "see " ++ link ++ " next https://example.org";
        var match = try re.search(line, .{});
        defer match.deinit();
        try std.testing.expectEqualStrings(link, line[@intCast(match.starts()[0])..@intCast(match.ends()[0])]);
    }
}
