//! Command-only executable Worker for short, synchronous operations.
//! The host owns the frontend connection. This process speaks Worker v1.
const std = @import("std");
const eql = std.mem.eql;

pub const AcpContext = struct {
    readTextFile: bool,
    writeTextFile: bool,
    terminal: bool,
    planUpdates: bool,
};

pub const Input = struct {
    arguments: []const u8,
    session: struct { id: []const u8, cwd: []const u8 },
    acp: ?AcpContext = null,
};

pub const Command = struct {
    name: []const u8,
    description: []const u8,
    /// Input and arena live for this request. Return static or arena-backed UTF-8.
    run: *const fn (arena: std.mem.Allocator, input: Input) anyerror![]const u8,
};

const base = [_][]const u8{ "tools", "commands", "session_hooks", "cancel", "progress" };
const offered = base ++ [_][]const u8{"acp_context"};

fn send(io: std.Io, a: std.mem.Allocator, frame: anytype) !void {
    var line = std.Io.Writer.Allocating.init(a);
    defer line.deinit();
    try std.json.Stringify.value(frame, .{}, &line.writer);
    try line.writer.writeByte('\n');
    try std.Io.File.stdout().writeStreamingAll(io, line.written());
}

fn respond(io: std.Io, a: std.mem.Allocator, id: u64, result: anytype) !void {
    try send(io, a, .{ .type = "response", .id = id, .ok = true, .result = result });
}

fn fail(io: std.Io, a: std.mem.Allocator, id: u64, code: []const u8) !void {
    try send(io, a, .{ .type = "response", .id = id, .ok = false, .@"error" = .{ .code = code } });
}

fn negotiate(a: std.mem.Allocator, line: []const u8, plugin_id: []const u8) !bool {
    const Ack = struct {
        type: []const u8,
        protocolMajor: u32,
        protocolMinor: u32,
        pluginId: []const u8,
        capabilities: []const []const u8,
    };
    const ack = try std.json.parseFromSliceLeaky(Ack, a, line, .{ .ignore_unknown_fields = true });
    if (!eql(u8, ack.type, "hello_ok") or ack.protocolMajor != 1 or ack.protocolMinor != 0 or !eql(u8, ack.pluginId, plugin_id))
        return error.InvalidHandshake;
    for (base) |cap| {
        for (ack.capabilities) |item| {
            if (eql(u8, cap, item)) break;
        } else return error.InvalidHandshake;
    }
    for (ack.capabilities) |item| if (eql(u8, item, "acp_context")) return true;
    return false;
}

/// Use the full Worker protocol for asynchronous work and live cancellation.
/// A late cancel for a completed command requires no second response.
pub fn serve(init: std.process.Init, commands: []const Command) !void {
    const io = init.io;
    const gpa = init.gpa;
    const startup = init.arena.allocator();
    const args = try init.minimal.args.toSlice(startup);
    if (args.len != 3 or !eql(u8, args[1], "--worker")) return error.ExpectedWorker;
    const id = args[2];
    try send(io, gpa, .{
        .type = "hello",
        .protocolMajor = 1,
        .protocolMinor = 0,
        .pluginId = id,
        .pluginApiMajor = 1,
        .capabilities = offered,
        .requires = base,
    });
    const buffer = try startup.alloc(u8, 1024 * 1024);
    var stdin = std.Io.File.stdin().readerStreaming(io, buffer);
    const ack = (try stdin.interface.takeDelimiter('\n')) orelse return;
    const has_context = try negotiate(startup, ack, id);
    var setup = false;
    var active_id: ?[]const u8 = null;
    defer if (active_id) |sid| gpa.free(sid);
    while (try stdin.interface.takeDelimiter('\n')) |line| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const Frame = struct {
            type: enum { request, cancel },
            id: u64,
            op: ?enum { setup, session_open, command_execute, session_close, dispose } = null,
            payload: std.json.Value = .null,
        };
        const req = try std.json.parseFromSliceLeaky(Frame, a, line, .{ .ignore_unknown_fields = true });
        if (req.type == .cancel) continue;
        const op = req.op orelse return error.InvalidRequest;
        if (op != .setup and !setup) return error.ExpectedSetup;
        switch (op) {
            .setup => {
                if (setup) return error.DuplicateSetup;
                const Entry = struct { name: []const u8, description: []const u8 };
                const catalog = try a.alloc(Entry, commands.len);
                for (commands, catalog) |cmd, *entry| entry.* = .{ .name = cmd.name, .description = cmd.description };
                try respond(io, a, req.id, .{ .tools = [_][]const u8{}, .commands = catalog, .hooks = [_][]const u8{} });
                setup = true;
            },
            .session_open, .session_close => {
                const view = try std.json.parseFromValueLeaky(struct { session: struct { id: []const u8 } }, a, req.payload, .{ .ignore_unknown_fields = true });
                if (op == .session_open) {
                    if (active_id != null) return error.InvalidSession;
                    active_id = try gpa.dupe(u8, view.session.id);
                } else {
                    if (active_id == null or !eql(u8, active_id.?, view.session.id)) return error.InvalidSession;
                    gpa.free(active_id.?);
                    active_id = null;
                }
                try respond(io, a, req.id, null);
            },
            .command_execute => {
                const input = try std.json.parseFromValueLeaky(Input, a, req.payload, .{ .ignore_unknown_fields = true });
                if (active_id == null or !eql(u8, active_id.?, input.session.id)) return error.InvalidSession;
                if (input.acp != null and !has_context) return error.InvalidRequest;
                const name = req.payload.object.get("name") orelse return error.InvalidRequest;
                if (name != .string or input.arguments.len > 8192) return error.InvalidRequest;
                for (commands) |cmd| {
                    if (!eql(u8, cmd.name, name.string)) continue;
                    const result = cmd.run(a, input) catch {
                        try fail(io, a, req.id, "HANDLER_FAILED");
                        break;
                    };
                    if (result.len > 50 * 1024 or !std.unicode.utf8ValidateSlice(result)) {
                        try fail(io, a, req.id, "INVALID_RESULT");
                    } else try respond(io, a, req.id, .{ .text = result });
                    break;
                } else try fail(io, a, req.id, "HANDLER_FAILED");
            },
            .dispose => return respond(io, a, req.id, null),
        }
    }
}

test "command worker accepts legacy hosts and binds ACP context to the negotiated handshake" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const encode = struct {
        fn frame(alloc: std.mem.Allocator, caps: []const []const u8) ![]const u8 {
            return std.json.Stringify.valueAlloc(alloc, .{
                .type = "hello_ok",
                .protocolMajor = 1,
                .protocolMinor = 0,
                .pluginId = "example",
                .capabilities = caps,
            }, .{});
        }
    }.frame;
    const legacy = try encode(a, &base);
    try std.testing.expect(!try negotiate(a, legacy, "example"));
    try std.testing.expectError(error.InvalidHandshake, negotiate(a, legacy, "other"));
    try std.testing.expect(try negotiate(a, try encode(a, &offered), "example"));
    try std.testing.expectError(error.InvalidHandshake, negotiate(a, try encode(a, &.{"acp_context"}), "example"));
}
