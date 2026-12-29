//! Agent-side ACP v1 over JSON-RPC. No dependency on the Zpi runtime or stdio.
const std = @import("std");

pub const schema = @import("schema.zig");
pub const permissions = @import("permissions.zig");
pub const protocol_version: u32 = 1;
pub const max_frame_bytes = 1024 * 1024;
const max_json_tokens = 8192;

pub const Agent = struct {
    name: []const u8,
    version: []const u8,
    capabilities: struct {
        loadSession: bool = false,
        promptCapabilities: struct {
            audio: bool = false,
            embeddedContext: bool = false,
            image: bool = false,
        } = .{},
        mcpCapabilities: struct {
            http: bool = false,
            sse: bool = false,
        } = .{},
    } = .{},
};

/// Optional features advertised by the client. These never grant permissions.
pub const ClientCapabilities = struct {
    read_text_file: bool = false,
    write_text_file: bool = false,
    terminal: bool = false,
    plan_updates: bool = false,

    fn flag(obj: std.json.ObjectMap, key: []const u8) bool {
        const value = obj.get(key) orelse return false;
        return value == .bool and value.bool;
    }

    fn parse(params: std.json.ObjectMap) ClientCapabilities {
        const caps = params.get("clientCapabilities") orelse return .{};
        if (caps != .object) return .{};
        const fs = caps.object.get("fs") orelse std.json.Value.null;
        const plan = caps.object.get("plan") orelse std.json.Value.null;
        return .{
            .read_text_file = fs == .object and flag(fs.object, "readTextFile"),
            .write_text_file = fs == .object and flag(fs.object, "writeTextFile"),
            .terminal = flag(caps.object, "terminal"),
            .plan_updates = plan == .object,
        };
    }
};

pub const Method = enum {
    @"session/new",
    @"session/load",
    @"session/set_config_option",
    @"session/set_mode",
    @"session/prompt",
    @"session/cancel",
    @"session/request_permission",
    unknown,
};

/// Values borrow the current frame. Copy anything retained after onMessage returns.
pub const Message = union(enum) {
    request: struct {
        id: std.json.Value,
        method: Method,
        name: []const u8,
        params: std.json.ObjectMap,
    },
    notification: struct {
        method: Method,
        name: []const u8,
        params: std.json.ObjectMap,
    },
    response: struct {
        id: std.json.Value,
        result: ?std.json.Value,
        err: ?std.json.Value,
    },
};

pub const ConfigSelectOption = schema.ConfigSelectOption;
pub const ConfigOption = schema.ConfigOption;
pub const SessionMode = schema.SessionMode;
pub const SessionModeState = schema.SessionModeState;
pub const AvailableCommand = schema.AvailableCommand;

/// One connection per peer. Agent strings and writer are borrowed. Use one
/// reader/dispatcher and a thread-safe allocator when sending from workers.
/// Stop all workers before releasing the connection or its writer.
pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    agent: Agent,
    client: ?ClientCapabilities = null,
    write_mutex: std.Io.Mutex = .init,
    write_failed: bool = false,

    fn send(self: *Connection, value: anytype) !void {
        self.write_mutex.lockUncancelable(self.io);
        defer self.write_mutex.unlock(self.io);
        if (self.write_failed) return error.WriteFailed;
        const encoded = try std.json.Stringify.valueAlloc(self.allocator, value, .{ .emit_null_optional_fields = false });
        defer self.allocator.free(encoded);
        // A partial frame cannot be recovered on a byte stream.
        errdefer self.write_failed = true;
        try self.writer.writeAll(encoded);
        try self.writer.writeByte('\n');
        try self.writer.flush();
    }

    pub fn respond(self: *Connection, id: std.json.Value, result: anytype) !void {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .result = result });
    }

    pub fn rpcError(self: *Connection, id: std.json.Value, code: i32, message: []const u8) !void {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .@"error" = .{ .code = code, .message = message } });
    }

    pub fn request(self: *Connection, id: []const u8, method: []const u8, params: anytype) !void {
        try self.send(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
    }

    pub fn notify(self: *Connection, method: []const u8, params: anytype) !void {
        try self.send(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    pub fn update(self: *Connection, session_id: []const u8, value: anytype) !void {
        try self.notify("session/update", .{ .sessionId = session_id, .update = value });
    }

    fn initialize(self: *Connection, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (self.client != null) return self.rpcError(id, -32600, "Already initialized");
        const version = params.get("protocolVersion") orelse return self.rpcError(id, -32602, "Missing protocolVersion");
        // A v1-only agent always offers v1. The client decides whether to continue.
        if (version != .number_string or (std.fmt.parseUnsigned(u16, version.number_string, 10) catch null) == null)
            return self.rpcError(id, -32602, "protocolVersion must be a uint16");
        try self.respond(id, .{
            .protocolVersion = protocol_version,
            .agentInfo = .{ .name = self.agent.name, .version = self.agent.version },
            .agentCapabilities = self.agent.capabilities,
            .authMethods = [_][]const u8{},
        });
        self.client = ClientCapabilities.parse(params);
    }

    /// Dispatch one complete JSON frame without a newline. Handshake and
    /// envelope errors are handled here. Handler errors propagate to the host.
    pub fn dispatch(self: *Connection, frame: []const u8, handler: anytype) !void {
        if (frame.len > max_frame_bytes) return self.rpcError(.null, -32001, "Frame too large");
        const parsed = parseFrame(self.allocator, frame) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return self.rpcError(.null, -32700, @errorName(err)),
        };
        defer parsed.deinit();
        if (parsed.value != .object) return self.rpcError(.null, -32600, "Expected request object");
        const obj = parsed.value.object;
        const has_id = obj.contains("id");
        const id = obj.get("id") orelse std.json.Value.null;
        const valid_id = id == .null or id == .string or
            (id == .number_string and std.mem.indexOfAny(u8, id.number_string, ".eE") == null);
        const version = obj.get("jsonrpc") orelse std.json.Value.null;
        const rpc2 = version == .string and std.mem.eql(u8, version.string, "2.0");
        const result = obj.get("result");
        const err = obj.get("error");
        if (!obj.contains("method") and (result != null or err != null)) {
            // Never respond to a response, including malformed and late replies.
            if (!rpc2 or !has_id or !valid_id or (result != null and err != null) or self.client == null) return;
            if (err) |e| if (e != .object) return;
            return handler.onMessage(self, Message{ .response = .{ .id = id, .result = result, .err = err } });
        }
        if (!valid_id) return self.rpcError(.null, -32600, "Invalid request id");
        const method = obj.get("method") orelse return self.rpcError(.null, -32600, "Missing method");
        if (!rpc2 or method != .string or result != null or err != null)
            return self.rpcError(id, -32600, "Invalid JSON-RPC 2.0 request");
        const params = obj.get("params") orelse std.json.Value{ .object = .empty };
        if (params != .object) return if (has_id) self.rpcError(id, -32602, "params must be an object") else {};
        const init = std.mem.eql(u8, method.string, "initialize");
        const kind = std.meta.stringToEnum(Method, method.string) orelse .unknown;
        if (!has_id) {
            if (self.client == null or init) return;
            switch (kind) {
                .@"session/cancel", .@"session/request_permission", .unknown => return handler.onMessage(self, Message{ .notification = .{
                    .method = kind,
                    .name = method.string,
                    .params = params.object,
                } }),
                else => return, // Never run request-only methods as notifications.
            }
        }
        if (init) return self.initialize(id, params.object);
        if (self.client == null) return self.rpcError(id, -32002, "Initialize must be called first");
        return handler.onMessage(self, Message{ .request = .{
            .id = id,
            .method = kind,
            .name = method.string,
            .params = params.object,
        } });
    }

    /// Read LF or CRLF frames until EOF. Recover from an oversized frame at
    /// the next newline. An incomplete final frame is never dispatched.
    pub fn serve(self: *Connection, reader: *std.Io.Reader, handler: anytype) !void {
        if (reader.buffer.len == 0) return;
        var line = std.Io.Writer.Allocating.init(self.allocator);
        defer line.deinit();
        while (true) {
            line.clearRetainingCapacity();
            _ = reader.streamDelimiterLimit(&line.writer, '\n', .limited(max_frame_bytes + 2)) catch |err| switch (err) {
                error.StreamTooLong => {
                    try self.rpcError(.null, -32001, "Frame too large");
                    _ = reader.discardDelimiterInclusive('\n') catch |discard_err| switch (discard_err) {
                        error.EndOfStream => return,
                        else => return discard_err,
                    };
                    continue;
                },
                error.WriteFailed => return error.OutOfMemory,
                error.ReadFailed => return err,
            };
            if (reader.bufferedLen() == 0) return;
            reader.toss(1);
            const frame = std.mem.trimEnd(u8, line.written(), "\r");
            if (frame.len != 0) try self.dispatch(frame, handler);
        }
    }
};

fn parseFrame(allocator: std.mem.Allocator, frame: []const u8) !std.json.Parsed(std.json.Value) {
    if (!std.unicode.utf8ValidateSlice(frame)) return error.InvalidUtf8;
    var scanner = std.json.Scanner.initCompleteInput(allocator, frame);
    defer scanner.deinit();
    for (0..max_json_tokens) |_| {
        const token = try scanner.next();
        if (scanner.stackHeight() > 32) return error.TooDeep;
        if (token == .end_of_document) return std.json.parseFromSlice(std.json.Value, allocator, frame, .{ .parse_numbers = false });
    }
    return error.TooComplex;
}

test {
    _ = schema;
    _ = permissions;
}

const TestPeer = struct {
    calls: usize = 0,
    replies: usize = 0,

    pub fn onMessage(self: *@This(), conn: *Connection, message: Message) !void {
        switch (message) {
            .request => |req| {
                self.calls += 1;
                try std.testing.expectEqual(Method.@"session/new", req.method);
                try conn.respond(req.id, .{ .sessionId = "fixture" });
            },
            .notification => return error.UnexpectedNotification,
            .response => |res| {
                self.replies += 1;
                try std.testing.expectEqualStrings("perm-1", res.id.string);
                try std.testing.expectEqualStrings("custom_yes", permissions.selectedOption(res.result.?.object).?);
            },
        }
    }
};

fn testConnection(output: *std.Io.Writer) Connection {
    return .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
        .writer = output,
        .agent = .{ .name = "fixture-agent", .version = "0.1" },
    };
}

const init_frame =
    \\{"jsonrpc":"2.0","id":"start","method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":true,"writeTextFile":"yes"},"terminal":true,"plan":{}}}}
;
const new_frame =
    \\{"jsonrpc":"2.0","id":9007199254740993,"method":"session/new","params":{"cwd":"/","mcpServers":[]}}
;

test "handshake is per connection, rejects bad versions, and preserves exact ids" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var conn = testConnection(&output.writer);
    var peer: TestPeer = .{};
    try conn.dispatch(new_frame, &peer);
    try conn.dispatch(
        \\{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":65536}}
    , &peer);
    try std.testing.expect(conn.client == null);
    try std.testing.expectEqual(0, peer.calls);
    try conn.dispatch(init_frame, &peer);
    try std.testing.expect(conn.client.?.terminal and conn.client.?.read_text_file and conn.client.?.plan_updates);
    try std.testing.expect(!conn.client.?.write_text_file);
    try conn.dispatch(init_frame, &peer);
    try conn.dispatch(new_frame, &peer);
    try conn.dispatch(
        \\{"jsonrpc":"2.0","id":"perm-1","result":{"outcome":{"outcome":"selected","optionId":"custom_yes"}}}
    , &peer);
    try std.testing.expectEqual(1, peer.calls);
    try std.testing.expectEqual(1, peer.replies);
    var lines = std.mem.tokenizeScalar(u8, output.written(), '\n');
    for ([_][]const u8{ "\"code\":-32002", "\"code\":-32602", "fixture-agent", "\"code\":-32600", "\"id\":9007199254740993" }) |expected| {
        try std.testing.expect(std.mem.indexOf(u8, lines.next().?, expected) != null);
    }
    try std.testing.expect(lines.next() == null);
}

test "higher versions negotiate down, notifications never initialize or create sessions" {
    var output = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var conn = testConnection(&output.writer);
    var peer: TestPeer = .{};
    try conn.dispatch(
        \\{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":1}}
    , &peer);
    try std.testing.expect(conn.client == null and output.written().len == 0);
    try conn.dispatch(
        \\{"jsonrpc":"1.0","id":1,"method":"initialize","params":{"protocolVersion":1}}
    , &peer);
    try std.testing.expect(conn.client == null);
    try conn.dispatch(
        \\{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":2}}
    , &peer);
    try std.testing.expect(conn.client != null);
    try conn.dispatch(
        \\{"jsonrpc":"2.0","method":"session/new","params":{}}
    , &peer);
    try conn.dispatch(
        \\{"jsonrpc":"2.0","id":null,"method":"session/new","params":{}}
    , &peer);
    try conn.dispatch(
        \\{"jsonrpc":"2.0","id":"perm-1","result":{},"error":{"code":-32600,"message":"bad"}}
    , &peer);
    try std.testing.expectEqual(1, peer.calls);
    try std.testing.expectEqual(0, peer.replies);
    var lines = std.mem.tokenizeScalar(u8, output.written(), '\n');
    for ([_][]const u8{ "\"code\":-32600", "\"protocolVersion\":1", "\"id\":null" }) |expected|
        try std.testing.expect(std.mem.indexOf(u8, lines.next().?, expected) != null);
    try std.testing.expect(lines.next() == null);
}

test "bounded framing recovers after oversized and invalid frames and ignores partial EOF" {
    const a = std.testing.allocator;
    var input = std.Io.Writer.Allocating.init(a);
    defer input.deinit();
    try input.writer.writeAll(init_frame ++ "\r\n\n");
    try input.writer.splatByteAll('x', max_frame_bytes + 40);
    try input.writer.writeAll("\n\xff\n" ++ new_frame ++ "\n" ++ new_frame);
    var reader = std.Io.Reader.fixed(input.written());
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    var conn = testConnection(&output.writer);
    var peer: TestPeer = .{};
    try conn.serve(&reader, &peer);
    try std.testing.expectEqual(1, peer.calls);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "Frame too large") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "InvalidUtf8") != null);
    try std.testing.expectError(error.TooDeep, parseFrame(a, "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[["));
}

test "failed output cannot append another frame to a partial response" {
    var buf: [10]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    var conn = testConnection(&writer);
    try std.testing.expectError(error.WriteFailed, conn.notify("session/update", .{}));
    try std.testing.expect(conn.write_failed);
    try std.testing.expectError(error.WriteFailed, conn.respond(.null, .{}));
}
