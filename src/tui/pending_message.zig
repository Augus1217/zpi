//! Pending messages and the identities of their last painted previews.
const std = @import("std");
const terminal = @import("terminal.zig");
const theme = @import("theme.zig");

pub const Kind = enum { steer, queued };
pub const Key = struct { kind: Kind, id: u64 };
pub const Preview = struct { key: Key, text: []const u8, number: usize = 1 };
pub const max_visible = 4;

pub const Frame = struct {
    top: usize = 0,
    keys: [max_visible]Key = undefined,
    len: usize = 0,

    pub fn keyAt(self: Frame, row: usize) ?Key {
        if (row < self.top) return null;
        const index = row - self.top;
        if (index >= self.len) return null;
        return self.keys[index];
    }
};

pub fn appendPreview(out: *std.ArrayList(u8), a: std.mem.Allocator, preview: Preview, width: usize) !void {
    var label: [48]u8 = undefined;
    const name = if (preview.key.kind == .steer) "steer" else "queued";
    const prefix = try std.fmt.bufPrint(&label, "[{s} {d}] ", .{ name, preview.number });
    const used = try terminal.appendClippedText(out, a, prefix, width);
    _ = try terminal.appendClippedText(out, a, preview.text, width - used);
}

/// Appends a compact, subtle-background recall hint line for pending queued/steer messages.
pub fn appendRecallHint(
    out: *std.ArrayList(u8),
    a: std.mem.Allocator,
    th: theme.Theme,
    previews: []const Preview,
    shown: usize,
    width: usize,
    clickable: bool,
) !void {
    if (previews.len == 0 or width == 0) return;
    var has_steer = false;
    var has_queued = false;
    for (previews) |item| switch (item.key.kind) {
        .steer => has_steer = true,
        .queued => has_queued = true,
    };

    const hidden = previews.len -| shown;
    var text_buf: [128]u8 = undefined;
    const body = if (clickable) blk: {
        const action = if (has_steer and has_queued)
            "↳ Click to recall · Alt+Up queued · Alt+Down steer"
        else if (has_steer)
            "↳ Click to recall · Alt+Down edit steer"
        else
            "↳ Click to recall · Alt+Up edit queued";
        if (hidden > 0) {
            break :blk try std.fmt.bufPrint(&text_buf, "(+{d} more) · {s}", .{ hidden, action });
        }
        break :blk action;
    } else blk: {
        break :blk if (has_steer and has_queued)
            "Alt+Up edit queued · Alt+Down edit steer"
        else if (has_steer)
            "Alt+Down edit steer"
        else
            "Alt+Up edit queued";
    };

    if (th.mode == .none) {
        var plain_buf: [140]u8 = undefined;
        const plain = try std.fmt.bufPrint(&plain_buf, "  {s}", .{body});
        _ = try terminal.appendClippedText(out, a, plain, width);
        return;
    }

    const indent: usize = if (width >= 4) 2 else 0;
    if (indent > 0) try out.appendNTimes(a, ' ', indent);
    const pill_budget = width -| indent;
    if (pill_budget == 0) return;

    var pill_buf: [140]u8 = undefined;
    const pill = if (pill_budget >= 3)
        try std.fmt.bufPrint(&pill_buf, " {s} ", .{body})
    else
        body;
    try th.appendOpen(out, a, theme.Theme.pending_hint);
    _ = try terminal.appendClippedText(out, a, pill, pill_budget);
    try th.appendClose(out, a);
}

test "appendRecallHint formats queued, steer, mixed, and overflow hints within width" {
    const a = std.testing.allocator;
    const q_only = [_]Preview{
        .{ .key = .{ .kind = .queued, .id = 1 }, .text = "next", .number = 1 },
    };
    const s_only = [_]Preview{
        .{ .key = .{ .kind = .steer, .id = 1 }, .text = "adjust", .number = 1 },
    };
    const mixed = [_]Preview{
        .{ .key = .{ .kind = .steer, .id = 1 }, .text = "adjust", .number = 1 },
        .{ .key = .{ .kind = .queued, .id = 2 }, .text = "next", .number = 1 },
        .{ .key = .{ .kind = .queued, .id = 3 }, .text = "later", .number = 2 },
    };

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);

    try appendRecallHint(&out, a, theme.Theme.init(.truecolor), &q_only, 1, 80, true);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Click to recall") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Alt+Up edit queued") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[2;") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b[0m"));
    try std.testing.expect(terminal.visibleWidth(out.items) <= 80);

    out.clearRetainingCapacity();
    try appendRecallHint(&out, a, theme.Theme.init(.truecolor), &s_only, 1, 80, true);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Click to recall") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Alt+Down edit steer") != null);

    out.clearRetainingCapacity();
    try appendRecallHint(&out, a, theme.Theme.init(.truecolor), &mixed, 2, 90, true);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "(+1 more)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Alt+Up queued") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Alt+Down steer") != null);
    try std.testing.expect(terminal.visibleWidth(out.items) <= 90);

    // Narrow width clipping and NO_COLOR hygiene.
    out.clearRetainingCapacity();
    try appendRecallHint(&out, a, theme.Theme.init(.truecolor), &mixed, 2, 18, true);
    try std.testing.expect(terminal.visibleWidth(out.items) <= 18);
    try std.testing.expect(std.mem.endsWith(u8, out.items, "\x1b[0m"));

    out.clearRetainingCapacity();
    try appendRecallHint(&out, a, theme.Theme.init(.none), &q_only, 1, 23, false);
    try std.testing.expectEqualStrings("  Alt+Up edit queued", out.items);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\x1b[") == null);
}
