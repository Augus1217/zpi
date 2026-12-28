//! Optional Herdr terminal multiplexer lifecycle reporting over Unix socket.
const std = @import("std");
const harness = @import("harness");

pub fn reportState(
    io: std.Io,
    h: *harness.Harness,
    seq: *std.atomic.Value(u64),
    state: []const u8,
) !void {
    const pane_id = h.environ.get("HERDR_PANE_ID") orelse return;
    if (!std.mem.eql(u8, h.environ.get("HERDR_ENV") orelse "", "1")) return;
    const socket_path = h.environ.get("HERDR_SOCKET_PATH") orelse return;
    if (pane_id.len == 0 or socket_path.len == 0) return;

    const session_path = h.store.file_path;
    const session_id = if (session_path) |path|
        std.fs.path.basename(path)
    else
        "zpi-memory";
    const report_seq = nextSeq(seq, std.Io.Timestamp.now(io, .real).toMilliseconds());
    var request_arena = std.heap.ArenaAllocator.init(h.gpa);
    defer request_arena.deinit();
    var request: std.Io.Writer.Allocating = .init(request_arena.allocator());
    try std.json.Stringify.value(.{
        .id = "zpi:lifecycle",
        .method = "pane.report_agent",
        .params = .{
            .pane_id = pane_id,
            .source = "zpi:cli",
            .agent = "zpi",
            .state = state,
            .seq = report_seq,
            .agent_session_path = session_path,
            .agent_session_id = if (session_path == null) session_id else null,
            .resume_argv = if (h.session_enabled and session_path != null) &.{ "zpi", "--session", session_path.? } else null,
        },
    }, .{}, &request.writer);
    try request.writer.writeByte('\n');
    const address = std.Io.net.UnixAddress.init(socket_path) catch return;
    var stream = address.connect(io) catch return;
    defer stream.close(io);
    var output_buffer: [4096]u8 = undefined;
    var writer = stream.writer(io, &output_buffer);
    try writer.interface.writeAll(request.written());
    try writer.interface.flush();
}

/// Herdr ignores reports whose sequence is at or below the last one it saw,
/// including after a zpi process restart. Anchoring to wall-clock milliseconds
/// guarantees strict monotonicity within a single process and provides a
/// best-effort floor across restarts (same-millisecond restarts or backward
/// host clock jumps are not coordinated across processes).
fn nextSeq(seq: *std.atomic.Value(u64), now_ms: i64) u64 {
    const floor: u64 = if (now_ms > 0) @intCast(now_ms) else 0;
    _ = seq.fetchMax(floor, .monotonic);
    return seq.fetchAdd(1, .monotonic) + 1;
}

pub fn releaseAgent(
    io: std.Io,
    h: *harness.Harness,
    seq: *std.atomic.Value(u64),
) !void {
    const pane_id = h.environ.get("HERDR_PANE_ID") orelse return;
    if (!std.mem.eql(u8, h.environ.get("HERDR_ENV") orelse "", "1")) return;
    const socket_path = h.environ.get("HERDR_SOCKET_PATH") orelse return;
    const report_seq = nextSeq(seq, std.Io.Timestamp.now(io, .real).toMilliseconds());
    var scratch = std.heap.ArenaAllocator.init(h.gpa);
    defer scratch.deinit();
    var request: std.Io.Writer.Allocating = .init(scratch.allocator());
    try std.json.Stringify.value(.{
        .id = "zpi:release",
        .method = "pane.release_agent",
        .params = .{ .pane_id = pane_id, .source = "zpi:cli", .agent = "zpi", .seq = report_seq },
    }, .{}, &request.writer);
    try request.writer.writeByte('\n');
    const address = std.Io.net.UnixAddress.init(socket_path) catch return;
    var stream = address.connect(io) catch return;
    defer stream.close(io);
    var buffer: [1024]u8 = undefined;
    var writer = stream.writer(io, &buffer);
    try writer.interface.writeAll(request.written());
    try writer.interface.flush();
}

test "herdr report sequence tracks wall clock across restarts" {
    var first: std.atomic.Value(u64) = .init(0);
    const a = nextSeq(&first, 1_700_000_000_000);
    const b = nextSeq(&first, 1_700_000_000_000);
    try std.testing.expectEqual(@as(u64, 1_700_000_000_001), a);
    try std.testing.expectEqual(a + 1, b);

    var restarted: std.atomic.Value(u64) = .init(0);
    const c = nextSeq(&restarted, 1_700_000_001_000);
    try std.testing.expect(c > b);

    const d = nextSeq(&restarted, 1_600_000_000_000);
    try std.testing.expectEqual(c + 1, d);

    // Best-effort cross-process behavior: same-millisecond or backward-clock
    // restarts still stay strictly monotonic within the new process.
    var same_ms: std.atomic.Value(u64) = .init(0);
    const e = nextSeq(&same_ms, 1_700_000_000_000);
    try std.testing.expectEqual(a, e);
    try std.testing.expectEqual(e + 1, nextSeq(&same_ms, 1_699_999_999_000));
}
