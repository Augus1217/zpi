//! Zpi's ACP v1 runtime adapter. The CLI supplies stdio. Embedders can use
//! their own streams, Worker plugins and stricter interactive approval limits.
const std = @import("std");
const harness = @import("harness");
const zpi = @import("zpi");

pub const sdk = @import("acp_sdk");
const schema = sdk.schema;
const permissions = sdk.permissions;
const unsandboxed_command_preview_max: usize = 4096;

pub const Options = struct {
    agent_name: []const u8 = "zpi",
    permissions: enum { client, once_only, deny } = .client,
    permission_timeout_ms: u32 = 5 * 60 * 1000,

    fn capabilityOptions(self: Options) []const sdk.permissions.Option {
        return switch (self.permissions) {
            .client => &capability_options,
            .once_only => &once_options,
            .deny => &.{},
        };
    }

    fn validate(self: Options) !void {
        if (self.agent_name.len == 0 or !std.unicode.utf8ValidateSlice(self.agent_name)) return error.InvalidAgentName;
    }
};

/// Return the longest valid UTF-8 prefix of `bytes` whose byte length is <= `max_bytes`.
fn utf8Prefix(bytes: []const u8, max_bytes: usize) []const u8 {
    if (bytes.len <= max_bytes) return bytes;
    var end = max_bytes;
    while (end > 0 and (bytes[end] & 0xc0) == 0x80) : (end -= 1) {}
    return bytes[0..end];
}

const PermissionToolCall = struct {
    title: []const u8,
    kind: ?[]const u8 = null,
    status: []const u8 = "in_progress",
    raw_input_command: ?[]const u8 = null,
    raw_input_truncated: bool = false,
    plan_text: ?[]const u8 = null,
};

const capability_options = [_]permissions.Option{
    .{ .optionId = "allow_once", .name = "Allow once", .kind = .allow_once },
    .{ .optionId = "allow_always", .name = "Allow this capability for this session", .kind = .allow_always },
    .{ .optionId = "reject_once", .name = "Reject", .kind = .reject_once },
};
const once_options = [_]permissions.Option{ capability_options[0], capability_options[2] };
const plan_options = [_]permissions.Option{
    .{ .optionId = "plan_approve", .name = "Approve plan", .kind = .allow_once },
    .{ .optionId = "plan_reject", .name = "Reject plan", .kind = .reject_once },
};

const JobId = union(enum) { text: []u8, number: []u8, null };

const PromptJob = struct {
    id: JobId,
    session_id: []u8,
    text: []u8,
    fn idValue(self: *const PromptJob) std.json.Value {
        return switch (self.id) {
            .text => |v| .{ .string = v },
            .number => |v| .{ .number_string = v },
            .null => .null,
        };
    }
    fn deinit(self: *PromptJob, a: std.mem.Allocator) void {
        switch (self.id) {
            .text => |v| a.free(v),
            .number => |v| a.free(v),
            .null => {},
        }
        a.free(self.session_id);
        a.free(self.text);
        a.destroy(self);
    }
};

const Server = struct {
    h: *harness.Harness,
    interrupt: *zpi.model.Interrupt,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    worker: ?std.Thread = null,
    conn: sdk.Connection,
    options: Options,
    pending: permissions.Registry = .{},
    busy: bool = false,
    eof: bool = false,
    session_id: ?[]u8 = null,
    // Serialized non-empty `mcpServers` JSON array from session/new or session/load
    // waiting to attach in secure mode until the first non-local prompt installs the
    // approval callback. Non-null iff deferred attachment is pending; null otherwise.
    pending_mcp_servers: ?[]u8 = null,
    published_plugin_commands: usize = 0,
    command_seq: u64 = 0,
    last_plan_hash: ?u64 = null,
    session_seq: u64 = 0,
    request_seq: u64 = 0,
    stop_reason: ?zpi.model.StopReason = null,
    turn_usage: harness.SessionUsageTracker = .{},
    // Historical prices are not persisted. Unknown totals stay unknown.
    session_usd: ?f64 = 0,

    pub fn onMessage(self: *Server, conn: *sdk.Connection, message: sdk.Message) !void {
        switch (message) {
            .notification => |msg| switch (msg.method) {
                .@"session/cancel" => try self.cancel(msg.params),
                .@"session/request_permission" => self.resolvePermission(msg.params.get("requestId") orelse return, permissions.selectedOption(msg.params)),
                else => {},
            },
            .response => |res| {
                const selected = if (res.err == null and res.result != null and res.result.? == .object)
                    permissions.selectedOption(res.result.?.object)
                else
                    null;
                self.resolvePermission(res.id, selected);
            },
            .request => |req| switch (req.method) {
                .@"session/new" => try self.newSession(req.id, req.params),
                .@"session/load" => try self.loadSession(req.id, req.params),
                .@"session/set_config_option" => try self.setConfigOption(req.id, req.params),
                .@"session/set_mode" => try self.setMode(req.id, req.params),
                .@"session/prompt" => try self.prompt(req.id, req.params),
                // Legacy clients reply by method. Still require an exact request ID.
                .@"session/request_permission" => self.resolvePermission(req.params.get("requestId") orelse req.id, permissions.selectedOption(req.params)),
                .@"session/cancel", .unknown => try conn.rpcError(req.id, -32601, "Method not found"),
            },
        }
    }

    fn isBusy(self: *Server) bool {
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        return self.busy;
    }

    const ConfigSelectOption = sdk.ConfigSelectOption;
    const ConfigOption = sdk.ConfigOption;
    const SessionMode = sdk.SessionMode;
    const SessionModeState = sdk.SessionModeState;

    const available_modes = [_]SessionMode{
        .{ .id = "default", .name = "Default", .description = "Full workspace tool set (subject to active security policy)" },
        .{ .id = "plan", .name = "Plan", .description = "Read-only planning mode (file inspection, search, todo, questions, and exit_plan approval)" },
        .{ .id = "read-only", .name = "Read-only", .description = "Read-only workspace mode for answering and inspection (no file writes, shell, todo, questions, or plan approval)" },
    };

    fn modeId(self: *const Server) []const u8 {
        return switch (self.h.session_mode) {
            .default => "default",
            .plan => "plan",
            .read_only => "read-only",
        };
    }

    fn modeFromId(raw: []const u8) ?harness.SessionMode {
        if (std.mem.eql(u8, raw, "default")) return .default;
        if (std.mem.eql(u8, raw, "plan")) return .plan;
        if (std.mem.eql(u8, raw, "read-only")) return .read_only;
        return null;
    }

    fn modeState(self: *const Server) SessionModeState {
        return .{
            .currentModeId = self.modeId(),
            .availableModes = &available_modes,
        };
    }

    const thinking_levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    const mode_options = [_]ConfigSelectOption{
        .{ .value = "default", .name = "Default" },
        .{ .value = "plan", .name = "Plan (read-only)" },
        .{ .value = "read-only", .name = "Read-only" },
    };

    fn configOptions(self: *Server, allocator: std.mem.Allocator) ![]ConfigOption {
        return self.configOptionsFor(allocator, self.modeId());
    }

    fn configOptionsFor(self: *Server, allocator: std.mem.Allocator, mode_id: []const u8) ![]ConfigOption {
        const result = try self.h.switchModel("");
        var model_list = switch (result) {
            .listed => |list| list,
            .switched => unreachable,
        };
        defer model_list.deinit();

        const options = try allocator.alloc(ConfigSelectOption, model_list.choices.len);
        var current_value: []const u8 = "";
        for (model_list.choices, options) |choice, *option| {
            const value = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ choice.provider, choice.id });
            const name = try std.fmt.allocPrint(allocator, "{s} / {s}", .{ choice.provider, choice.id });
            option.* = .{ .value = value, .name = name };
            if (std.mem.eql(u8, choice.provider, model_list.active_provider) and
                std.mem.eql(u8, choice.id, model_list.active_model))
            {
                current_value = value;
            }
        }
        if (current_value.len == 0) {
            current_value = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ model_list.active_provider, model_list.active_model });
        }
        const thought_options = try allocator.alloc(ConfigSelectOption, thinking_levels.len);
        for (thinking_levels, thought_options) |level, *option| option.* = .{ .value = level, .name = level };
        const config_options = try allocator.alloc(ConfigOption, 3);
        config_options[0] = .{
            .id = "model",
            .name = "Model",
            .category = "model",
            .type = "select",
            .currentValue = current_value,
            .options = options,
        };
        config_options[1] = .{
            .id = "thought_level",
            .name = "Reasoning effort",
            .category = "thought_level",
            .type = "select",
            .currentValue = @tagName(self.h.statusSummary().thinking_level),
            .options = thought_options,
        };
        config_options[2] = .{
            .id = "mode",
            .name = "Mode",
            .category = "mode",
            .type = "select",
            .currentValue = mode_id,
            .options = &mode_options,
        };
        return config_options;
    }

    fn publishConfig(self: *Server, a: std.mem.Allocator) !void {
        try self.conn.update(self.session_id.?, schema.ConfigUpdate{ .configOptions = try self.configOptions(a) });
    }

    fn publishMode(self: *Server) !void {
        try self.conn.update(self.session_id.?, .{
            .sessionUpdate = "current_mode_update",
            .currentModeId = self.modeId(),
        });
        try self.sendAvailableCommands(self.session_id.?);
    }

    fn modeSwitchError(self: *Server, id: std.json.Value, err: anyerror) !void {
        const message: []const u8 = switch (err) {
            error.BackgroundTasksActive => "Cannot change mode while background jobs are running; finish or stop them first",
            else => @errorName(err),
        };
        return self.conn.rpcError(id, -32603, message);
    }

    fn setConfigOption(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.conn.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?))
            return self.conn.rpcError(id, -32602, "Unknown sessionId");
        if (self.isBusy()) return self.conn.rpcError(id, -32603, "Cannot change settings while a prompt is in progress");
        const config_id = params.get("configId") orelse return self.conn.rpcError(id, -32602, "Missing configId");
        if (config_id != .string) return self.conn.rpcError(id, -32602, "configId must be a string");
        const is_model = std.mem.eql(u8, config_id.string, "model");
        const is_thought = std.mem.eql(u8, config_id.string, "thought_level");
        const is_mode = std.mem.eql(u8, config_id.string, "mode");
        if (!is_model and !is_thought and !is_mode) return self.conn.rpcError(id, -32602, "Unknown config option");
        const value = params.get("value") orelse return self.conn.rpcError(id, -32602, "Missing value");
        if (value != .string or value.string.len == 0) return self.conn.rpcError(id, -32602, "Config value must be a nonempty string");
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        const before = self.configOptions(allocator) catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        const index: usize = if (is_model) 0 else if (is_thought) 1 else 2;
        var valid = false;
        for (before[index].options) |option| {
            if (std.mem.eql(u8, option.value, value.string)) {
                valid = true;
                break;
            }
        }
        if (!valid) return self.conn.rpcError(id, -32602, "Value is not an available option");
        if (is_model) {
            _ = self.h.switchModel(value.string) catch |err| return self.conn.rpcError(id, -32602, @errorName(err));
        } else if (is_thought) {
            _ = self.h.setThinking(value.string) catch |err| return self.conn.rpcError(id, -32602, @errorName(err));
        } else {
            const mode = modeFromId(value.string) orelse return self.conn.rpcError(id, -32602, "Unknown modeId");
            self.h.setSessionMode(mode) catch |err| return self.modeSwitchError(id, err);
            try self.publishMode();
        }
        const options = self.configOptions(allocator) catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        return self.conn.respond(id, .{ .configOptions = options });
    }

    fn setMode(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.conn.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?))
            return self.conn.rpcError(id, -32602, "Unknown sessionId");
        if (self.isBusy()) return self.conn.rpcError(id, -32603, "Cannot change settings while a prompt is in progress");
        const mode_val = params.get("modeId") orelse return self.conn.rpcError(id, -32602, "Missing modeId");
        if (mode_val != .string) return self.conn.rpcError(id, -32602, "modeId must be a string");
        const mode = modeFromId(mode_val.string) orelse return self.conn.rpcError(id, -32602, "Unknown modeId");
        self.h.setSessionMode(mode) catch |err| return self.modeSwitchError(id, err);
        try self.conn.respond(id, struct {}{});
        try self.publishMode();
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        // The mode is already committed and acknowledged. A broken model
        // catalog must not disconnect the editor or cause a second reply.
        self.publishConfig(arena.allocator()) catch {};
    }

    /// Validate and (in secure mode) serialize non-empty `mcpServers` BEFORE
    /// committing a session switch so allocation/validation failures leave the
    /// prior session untouched.
    fn stageSessionMcpServers(self: *Server, servers_val: ?std.json.Value) !?[]u8 {
        const value = servers_val orelse return null;
        if (value != .array) return error.InvalidMcpServers;
        if (self.h.security_policy.mode != .secure) return null;
        if (value.array.items.len == 0) return null;
        return try std.json.Stringify.valueAlloc(self.h.gpa, value, .{});
    }

    /// Unblock any lingering background-subagent approval waits, join running
    /// background subagents cleanly, and reset stale turn cancellation before
    /// attaching a new session's MCP servers.
    fn resetSessionBoundary(self: *Server, reason: harness.Harness.PluginSessionStart) void {
        self.interrupt.trigger();
        self.mutex.lockUncancelable(self.h.io);
        self.pending.cancelAllLocked(null);
        self.condition.broadcast(self.h.io);
        self.mutex.unlock(self.h.io);
        self.h.subagent_manager.stopAll(self.h.gpa, self.h.io);
        self.interrupt.reset();
        self.h.endExternalPluginSession(reason);
        self.session_seq += 1;
        self.last_plan_hash = null;
        self.session_usd = if (reason == .new) 0 else null;
        if (self.session_id) |old| self.h.gpa.free(old);
        self.session_id = null;
    }

    /// Apply previously staged `mcpServers` after a session switch succeeds.
    /// Always tears down the prior session's MCP servers immediately so no
    /// tools or prompt commands leak across sessions.
    fn applySessionMcpServers(self: *Server, servers_val: ?std.json.Value, staged_json: ?[]u8) !void {
        if (self.pending_mcp_servers) |old| {
            self.h.gpa.free(old);
            self.pending_mcp_servers = null;
        }
        if (self.h.security_policy.mode != .secure) {
            if (staged_json) |s| self.h.gpa.free(s);
            try self.attachSessionMcpServers(servers_val);
            return;
        }
        self.h.clearSessionMcpServers();
        self.pending_mcp_servers = staged_json;
    }

    /// Attach deferred secure-mode `mcpServers` once the approval callback is active.
    /// Preserves `pending_mcp_servers` if cancelled so a subsequent prompt can retry;
    /// returns `true` when one or more servers attached (so callers can refresh commands).
    fn attachPendingSessionMcpServers(self: *Server) !bool {
        if (self.interrupt.isCanceled()) return error.Canceled;
        const json = self.pending_mcp_servers orelse return false;
        const parsed = std.json.parseFromSlice(std.json.Value, self.h.gpa, json, .{ .parse_numbers = false }) catch return error.InvalidMcpServers;
        defer parsed.deinit();
        self.attachSessionMcpServers(parsed.value) catch |err| {
            if (err == error.Canceled or self.interrupt.isCanceled()) return error.Canceled;
            return err;
        };
        if (self.interrupt.isCanceled()) return error.Canceled;
        self.h.gpa.free(json);
        self.pending_mcp_servers = null;
        return self.h.session_mcp_started > 0;
    }

    fn attachSessionMcpServers(self: *Server, servers_val: ?std.json.Value) !void {
        const value = servers_val orelse {
            self.h.clearSessionMcpServers();
            return;
        };
        if (value != .array) return error.InvalidMcpServers;
        var scratch = std.heap.ArenaAllocator.init(self.h.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();

        var specs: std.ArrayList(harness.Harness.SessionMcpSpec) = .empty;
        for (value.array.items) |item| {
            if (item != .object) continue;
            const obj = item.object;
            const name_val = obj.get("name") orelse continue;
            if (name_val != .string or name_val.string.len == 0) continue;

            const type_str: []const u8 = if (obj.get("type")) |tv|
                (if (tv == .string) tv.string else "")
            else
                "";

            if (std.mem.eql(u8, type_str, "http") or std.mem.eql(u8, type_str, "sse")) {
                const url_val = obj.get("url") orelse continue;
                if (url_val != .string or url_val.string.len == 0) continue;
                var hdrs: std.ArrayList(std.http.Header) = .empty;
                if (obj.get("headers")) |hv| {
                    if (hv == .array) {
                        for (hv.array.items) |entry| {
                            if (entry != .object) continue;
                            const hk = entry.object.get("name") orelse continue;
                            const val = entry.object.get("value") orelse continue;
                            if (hk == .string and val == .string and hk.string.len > 0) {
                                try hdrs.append(a, .{ .name = hk.string, .value = val.string });
                            }
                        }
                    }
                }
                try specs.append(a, .{
                    .name = name_val.string,
                    .transport = if (std.mem.eql(u8, type_str, "http")) .http else .sse,
                    .url = url_val.string,
                    .headers = hdrs.items,
                });
            } else if (type_str.len == 0 or std.mem.eql(u8, type_str, "stdio")) {
                const cmd_val = obj.get("command") orelse continue;
                if (cmd_val != .string or cmd_val.string.len == 0) continue;
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.append(a, cmd_val.string);
                if (obj.get("args")) |av| {
                    if (av == .array) {
                        for (av.array.items) |arg| {
                            if (arg == .string) try argv.append(a, arg.string);
                        }
                    }
                }
                var env_list: std.ArrayList(zpi.sandbox.EnvEntry) = .empty;
                if (obj.get("env")) |ev| {
                    if (ev == .array) {
                        for (ev.array.items) |entry| {
                            if (entry != .object) continue;
                            const ek = entry.object.get("name") orelse continue;
                            const val = entry.object.get("value") orelse continue;
                            if (ek == .string and val == .string and ek.string.len > 0) {
                                try env_list.append(a, .{ .name = ek.string, .value = val.string });
                            }
                        }
                    }
                }
                try specs.append(a, .{
                    .name = name_val.string,
                    .transport = .stdio,
                    .argv = argv.items,
                    .env = env_list.items,
                });
            }
        }
        try self.h.setSessionMcpServers(specs.items);
    }

    fn openPluginSession(self: *Server, reason: harness.Harness.PluginSessionStart) void {
        const client = self.conn.client.?;
        self.h.beginAcpPluginSession(reason, .{
            .readTextFile = client.read_text_file,
            .writeTextFile = client.write_text_file,
            .terminal = client.terminal,
            .planUpdates = client.plan_updates,
        });
    }

    fn newSession(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (self.isBusy()) return self.conn.rpcError(id, -32603, "Agent is busy");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        const cwd = params.get("cwd") orelse return self.conn.rpcError(id, -32602, "Missing cwd");
        if (cwd != .string or !std.fs.path.isAbsolute(cwd.string)) return self.conn.rpcError(id, -32602, "cwd must be an absolute path");
        if (params.get("mcpServers")) |servers| {
            if (servers != .array) return self.conn.rpcError(id, -32602, "mcpServers must be an array");
        }
        const requested = try std.fs.path.resolveAlloc(self.h.gpa, &.{cwd.string});
        defer self.h.gpa.free(requested);
        const active = try std.fs.path.resolveAlloc(self.h.gpa, &.{self.h.runtime.cwd});
        defer self.h.gpa.free(active);
        if (!std.mem.eql(u8, requested, active)) {
            const message = try self.h.gpa.print("ACP session cwd {s} does not match the zpi working directory {s}; start zpi with --cwd pointing at the project", .{ requested, active });
            defer self.h.gpa.free(message);
            return self.conn.rpcError(id, -32602, message);
        }
        const staged_mcp = self.stageSessionMcpServers(params.get("mcpServers")) catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        var staged_owned = true;
        errdefer if (staged_owned) if (staged_mcp) |s| self.h.gpa.free(s);
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        // Prepare config options before mutating the active session so a broken
        // catalog leaves the prior session and its mode untouched.
        const options = self.configOptionsFor(arena.allocator(), "default") catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        _ = self.h.newSessionMaterialized() catch |err| {
            if (staged_mcp) |s| self.h.gpa.free(s);
            staged_owned = false;
            return self.conn.rpcError(id, -32603, @errorName(err));
        };
        staged_owned = false;
        self.resetSessionBoundary(.new);
        // Restore default mode (and pre-read-only sandbox) BEFORE starting
        // compatibility-mode session MCP servers so they do not inherit read-only.
        self.h.setSessionMode(.default) catch {};
        self.applySessionMcpServers(params.get("mcpServers"), staged_mcp) catch |err|
            return self.conn.rpcError(id, -32603, @errorName(err));
        self.session_id = if (self.h.store.file_path) |path|
            try self.h.gpa.dupe(u8, path)
        else
            try self.h.gpa.print("zpi-{d}", .{self.session_seq});
        self.openPluginSession(.new);
        try self.conn.respond(id, .{
            .sessionId = self.session_id.?,
            .modes = self.modeState(),
            .configOptions = options,
        });
        try self.sendAvailableCommands(self.session_id.?);
    }

    /// `session/load` restores a previous Zpi session and replays its transcript
    /// as `session/update` notifications, as ACP clients expect after a reconnect.
    fn loadSession(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        if (!self.h.session_enabled) return self.conn.rpcError(id, -32002, "Session loading is disabled");
        if (self.isBusy()) return self.conn.rpcError(id, -32603, "Agent is busy");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        const session_value = params.get("sessionId") orelse return self.conn.rpcError(id, -32602, "Missing sessionId");
        if (params.get("mcpServers")) |servers| {
            if (servers != .array) return self.conn.rpcError(id, -32602, "mcpServers must be an array");
        }
        if (session_value != .string) return self.conn.rpcError(id, -32602, "sessionId must be a string");
        const path = session_value.string;
        if (std.mem.startsWith(u8, path, "zpi-")) return self.conn.rpcError(id, -32002, "This session ID was issued without persistent history. Start a new Zpi thread.");
        const directory = try self.h.sessionDirectory(self.h.gpa);
        defer self.h.gpa.free(directory);
        const filename = std.fs.path.basename(path);
        if (!std.mem.endsWith(u8, filename, ".jsonl") or std.mem.indexOfScalar(u8, path, 0) != null)
            return self.conn.rpcError(id, -32002, "Unknown sessionId");
        const expected = try std.fs.path.join(self.h.gpa, &.{ directory, filename });
        defer self.h.gpa.free(expected);
        if (!std.mem.eql(u8, expected, path)) return self.conn.rpcError(id, -32002, "Unknown sessionId");

        const cwd = params.get("cwd") orelse return self.conn.rpcError(id, -32602, "Missing cwd");
        if (cwd != .string or !std.fs.path.isAbsolute(cwd.string) or std.mem.indexOfScalar(u8, cwd.string, 0) != null)
            return self.conn.rpcError(id, -32602, "cwd must be an absolute path");
        const requested_cwd = try std.fs.path.resolveAlloc(self.h.gpa, &.{cwd.string});
        defer self.h.gpa.free(requested_cwd);
        const active_cwd = try std.fs.path.resolveAlloc(self.h.gpa, &.{self.h.runtime.cwd});
        defer self.h.gpa.free(active_cwd);
        if (!std.mem.eql(u8, requested_cwd, active_cwd)) return self.conn.rpcError(id, -32602, "session cwd does not match the zpi working directory");
        const staged_mcp = self.stageSessionMcpServers(params.get("mcpServers")) catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        var staged_owned = true;
        errdefer if (staged_owned) if (staged_mcp) |s| self.h.gpa.free(s);
        _ = self.h.resumeSessionForWorkspace(path, requested_cwd) catch |err| {
            if (staged_mcp) |s| self.h.gpa.free(s);
            staged_owned = false;
            return self.conn.rpcError(id, -32002, @errorName(err));
        };
        staged_owned = false;
        self.resetSessionBoundary(.@"resume");
        // Restore default mode (and pre-read-only sandbox) BEFORE starting
        // compatibility-mode session MCP servers so they do not inherit read-only.
        self.h.setSessionMode(.default) catch {};
        self.applySessionMcpServers(params.get("mcpServers"), staged_mcp) catch |err|
            return self.conn.rpcError(id, -32603, @errorName(err));
        // Replay the active branch so the editor can render prior turns.
        const entries = self.h.store.activePath(self.h.gpa) catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        defer self.h.gpa.free(entries);
        for (entries) |entry| {
            const message = entry.message;
            switch (message.role) {
                .user => for (message.content) |part| if (part == .text) try self.conn.update(path, schema.Chunk{
                    .sessionUpdate = .user_message_chunk,
                    .content = .{ .text = part.text },
                    .messageId = entry.id,
                }),
                .assistant => for (message.content) |part| switch (part) {
                    .text => |text| try self.conn.update(path, schema.Chunk{
                        .sessionUpdate = .agent_message_chunk,
                        .content = .{ .text = text },
                        .messageId = entry.id,
                    }),
                    .tool_call => |call| try self.conn.update(path, schema.ToolCall{
                        .toolCallId = call.id,
                        .title = call.name,
                        .name = call.name,
                        .kind = toolKind(call.name),
                        .rawInput = call.arguments,
                    }),
                    else => {},
                },
                .tool_result => if (message.tool_call_id) |call_id| {
                    for (message.content) |part| if (part == .text) {
                        try self.conn.update(path, schema.ToolUpdate{
                            .toolCallId = call_id,
                            .status = if (message.is_error) .failed else .completed,
                            .content = &.{.{ .content = .{ .text = part.text } }},
                        });
                    };
                },
                .system => {},
            }
        }
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const options = self.configOptions(arena.allocator()) catch |err| return self.conn.rpcError(id, -32603, @errorName(err));
        self.session_id = try self.h.gpa.dupe(u8, path);
        self.openPluginSession(.@"resume");
        try self.conn.respond(id, .{ .modes = self.modeState(), .configOptions = options });
        try self.sendAvailableCommands(self.session_id.?);
    }

    /// ACP v1 advertises slash commands through a session notification. Built-in
    /// TUI-only commands are omitted: they change editor state, not the agent.
    fn sendAvailableCommands(self: *Server, session_id: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var commands: std.ArrayList(sdk.AvailableCommand) = .empty;
        const mode = self.h.session_mode;
        try commands.append(a, .{
            .name = "reload",
            .description = "Reload active model and credentials (/reload [models|status])",
        });
        if (mode == .default) {
            try commands.append(a, .{
                .name = "goal",
                .description = "Run autonomous goal loop until verified (/goal [--max-iterations N] [--verify CMD] <objective> | status)",
            });
        }
        if (mode != .read_only) {
            try commands.append(a, .{
                .name = "plan",
                .description = "Toggle read-only Plan Mode (/plan [on|off|toggle|status])",
            });
            try commands.append(a, .{
                .name = "todo",
                .description = "Show current session task list",
            });
        }
        if (mode == .default) {
            try commands.append(a, .{
                .name = "diff",
                .description = "Show workspace git diff (/diff [--staged|--stat])",
            });
        }
        try commands.append(a, .{
            .name = "history",
            .description = "Inspect full active branch history including pre-compaction turns",
        });
        try commands.append(a, .{
            .name = "rewind",
            .description = if (mode == .default)
                "List, diff, or undo persisted file edit checkpoints (/rewind [list|diff|last|#id] [--branch [--summary]])"
            else
                "Inspect persisted file edit checkpoints (/rewind [list|diff])",
        });
        var plugin_count: usize = 0;
        var plugins = self.h.pluginCommands();
        while (plugins.next()) |command| {
            try commands.append(a, .{ .name = command.name[1..], .description = command.description });
            plugin_count += 1;
        }
        for (self.h.discovered_skills) |skill| {
            if (!skill.user_invocable) continue;
            try commands.append(a, .{
                .name = try a.print("skill:{s}", .{skill.name}),
                .description = if (skill.description.len > 0) skill.description else "Skill",
            });
        }
        for (self.h.discovered_templates) |template| {
            if (std.mem.startsWith(u8, template.name, "plugin:")) continue;
            try commands.append(a, .{ .name = try a.dupe(u8, template.name), .description = "Prompt template" });
        }
        if (mode == .default) {
            for (self.h.discovered_mcp_prompts) |mcp_prompt| {
                try commands.append(a, .{
                    .name = try a.dupe(u8, mcp_prompt.command_name),
                    .description = if (mcp_prompt.description.len > 0) mcp_prompt.description else "MCP prompt",
                });
            }
        }
        try self.conn.update(session_id, .{
            .sessionUpdate = "available_commands_update",
            .availableCommands = commands.items,
        });
        self.published_plugin_commands = plugin_count;
    }

    // Registrations are fixed for this process. A change in count signals
    // quarantine or a switch into/out of Plan mode.
    fn refreshPluginCommands(self: *Server) !void {
        if (self.h.plugin_count == 0) return;
        var count: usize = 0;
        var it = self.h.pluginCommands();
        while (it.next() != null) count += 1;
        if (count != self.published_plugin_commands) try self.sendAvailableCommands(self.session_id.?);
    }

    // Only commands that actually report progress need an editor tool card.
    // The command and its progress callbacks run on the same prompt thread.
    const CommandProgress = struct {
        server: *Server,
        id: []const u8,
        name: []const u8,
        opened: bool = false,
        completed: bool = false,

        fn emit(context: ?*anyopaque, result: zpi.agent.ToolResult) !void {
            const progress: *CommandProgress = @ptrCast(@alignCast(context.?));
            const server = progress.server;
            if (server.interrupt.isCanceled()) return error.Canceled;
            if (!progress.opened) {
                try server.conn.update(server.session_id.?, schema.ToolCall{
                    .toolCallId = progress.id,
                    .title = progress.name,
                    .kind = "other",
                    .status = .in_progress,
                });
                progress.opened = true;
            }
            try server.conn.update(server.session_id.?, schema.ToolUpdate{
                .toolCallId = progress.id,
                .status = .in_progress,
                .content = &.{.{ .content = .{ .text = result.text } }},
            });
        }

        fn close(self: CommandProgress) void {
            if (!self.opened) return;
            self.server.conn.update(self.server.session_id.?, schema.ToolUpdate{
                .toolCallId = self.id,
                .status = if (self.completed) .completed else .failed,
            }) catch {};
        }
    };

    /// Expand a registered slash command before the prompt reaches the model.
    /// Harness expansion covers the agent-facing commands; commands that only
    /// exist in the TUI are answered inline so they are not sent as text.
    fn resolveCommand(self: *Server, scratch: std.mem.Allocator, text: []const u8) !?[]const u8 {
        const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
        if (trimmed.len == 0 or trimmed[0] != '/') return text;
        const token_end = std.mem.indexOfAny(u8, trimmed, " \t\r\n") orelse trimmed.len;
        const token = trimmed[0..token_end];
        const local_reply = try self.runSessionCommand(scratch, trimmed, token, token_end);
        if (local_reply) |reply| {
            try self.conn.update(self.session_id orelse "", schema.Chunk{
                .sessionUpdate = .agent_message_chunk,
                .content = .{ .text = reply },
            });
            return null;
        }
        return text;
    }

    /// Commands that change session settings are executed here rather than sent
    /// to the model. The reply is emitted as an agent message chunk.
    fn runSessionCommand(self: *Server, scratch: std.mem.Allocator, trimmed: []const u8, token: []const u8, token_end: usize) !?[]const u8 {
        const arg = std.mem.trim(u8, trimmed[token_end..], " \t\r\n");
        // Reserve the namespace even when no workers are loaded. Mistyped
        // commands and their arguments must never become provider prompts.
        if (std.mem.startsWith(u8, token, "/plugin:")) {
            if (self.h.session_mode != .default) return "Plugin commands are disabled in read-only modes.";
            const args = std.mem.trimStart(u8, trimmed[token_end..], " \t\r\n");
            self.command_seq += 1;
            var progress: CommandProgress = .{
                .server = self,
                .id = try scratch.print("zpi-command-{d}", .{self.command_seq}),
                .name = token,
            };
            defer progress.close();
            const result = self.h.runPluginCommand(scratch, token, args, self.h.runtime.cancel, .{
                .context = &progress,
                .emit = CommandProgress.emit,
            }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.UnknownPluginCommand => return "Unknown plugin command.",
                else => return try scratch.print("Plugin command failed: {s}", .{@errorName(err)}),
            };
            if (self.interrupt.isCanceled()) return error.Canceled;
            progress.completed = true;
            return result.text;
        }
        if (std.mem.eql(u8, token, "/reload")) {
            const command = harness.ReloadCommand.parse(arg) orelse return harness.ReloadCommand.usage;
            if (command == .status) return try self.h.reloadStatusAlloc(scratch, false);
            const summary = self.h.reloadModels() catch |err|
                return try scratch.print("Reload failed (active configuration unchanged): {s}", .{@errorName(err)});
            self.publishConfig(scratch) catch |err|
                return try scratch.print("Reloaded {s}/{s}. Cannot refresh the model list: {s}", .{ summary.provider, summary.model, @errorName(err) });
            return try scratch.print("Reloaded model and credentials: {s}/{s}.", .{ summary.provider, summary.model });
        }
        if (std.mem.eql(u8, token, "/thinking")) {
            const level = if (arg.len == 0)
                self.h.statusSummary().thinking_level
            else
                self.h.setThinking(arg) catch return error.InvalidThinkingLevel;
            if (arg.len != 0) try self.publishConfig(scratch);
            return try scratch.print("Thinking level is {s}.", .{@tagName(level)});
        }
        if (std.mem.eql(u8, token, "/model")) {
            const summary = if (arg.len == 0)
                self.h.statusSummary()
            else switch (self.h.switchModel(arg) catch return error.InvalidModelReference) {
                .switched => |status| blk: {
                    try self.publishConfig(scratch);
                    break :blk status;
                },
                .listed => |list| blk: {
                    var owned = list;
                    owned.deinit();
                    break :blk self.h.statusSummary();
                },
            };
            return try scratch.print("Model is {s}/{s}.", .{ summary.provider, summary.model });
        }
        if (std.mem.eql(u8, token, "/compact")) {
            const compacted = self.h.compact(arg) catch return error.CompactionFailed;
            return try scratch.dupe(u8, if (compacted) "Context compacted." else "Nothing to compact.");
        }
        if (std.mem.eql(u8, token, "/goal")) {
            if (arg.len == 0 or std.mem.eql(u8, arg, "help") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
                return try scratch.dupe(u8, harness.goal.usage_text);
            }
            if (std.mem.eql(u8, arg, "status") or std.mem.eql(u8, arg, "--status")) {
                return try self.h.goalStatusText(scratch);
            }
            return null;
        }
        if (std.mem.eql(u8, token, "/plan")) {
            if (self.h.isReadOnlyMode()) {
                return try scratch.dupe(u8, "Read-only mode is active. Switch to default mode via session/set_mode before using Plan Mode.");
            }
            if (std.mem.eql(u8, arg, "status")) {
                return try scratch.dupe(u8, if (self.h.isPlanMode()) "Plan Mode is active (read-only)." else "Plan Mode is inactive.");
            }
            const next_state = if (arg.len == 0 or std.mem.eql(u8, arg, "toggle"))
                !self.h.isPlanMode()
            else if (std.mem.eql(u8, arg, "on") or std.mem.eql(u8, arg, "enable"))
                true
            else if (std.mem.eql(u8, arg, "off") or std.mem.eql(u8, arg, "disable"))
                false
            else
                return try scratch.dupe(u8, "Usage: /plan [on|off|toggle|status]");
            self.h.setPlanMode(next_state) catch |err|
                return try scratch.print("Cannot change mode: {s}", .{@errorName(err)});
            try self.publishMode();
            try self.publishConfig(scratch);
            return try scratch.dupe(u8, if (next_state) "Plan Mode enabled (read-only tools only)." else "Plan Mode disabled (full tool set restored).");
        }
        if (std.mem.eql(u8, token, "/todo")) {
            return try self.h.formatTodoList(scratch);
        }
        if (std.mem.eql(u8, token, "/diff")) {
            return try self.h.gitDiff(scratch, arg);
        }
        if (std.mem.eql(u8, token, "/history")) {
            return try self.h.formatHistorySummary(scratch, arg);
        }
        if (std.mem.eql(u8, token, "/rewind")) {
            return try self.h.rewind(scratch, arg);
        }
        if (std.mem.eql(u8, token, "/cost") or std.mem.eql(u8, token, "/stats") or std.mem.eql(u8, token, "/context") or
            std.mem.eql(u8, token, "/session") or std.mem.eql(u8, token, "/jobs") or
            std.mem.eql(u8, token, "/auth"))
        {
            return try scratch.print("Use the Zpi terminal UI for {s}.", .{token});
        }
        if (std.mem.eql(u8, token, "/help") or std.mem.eql(u8, token, "/hotkeys")) {
            return try scratch.dupe(u8, "Slash commands: use the command list in the composer, or type /skill:NAME or a prompt template name.");
        }
        return null;
    }

    fn prompt(self: *Server, id: std.json.Value, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return self.conn.rpcError(id, -32602, "Missing sessionId");
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?)) return self.conn.rpcError(id, -32602, "Unknown sessionId");
        const blocks = params.get("prompt") orelse return self.conn.rpcError(id, -32602, "Missing prompt");
        if (blocks != .array) return self.conn.rpcError(id, -32602, "prompt must be an array");
        if (self.isBusy()) return self.conn.rpcError(id, -32603, "Prompt already in progress");
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.h.gpa);
        for (blocks.array.items) |block| {
            if (block != .object) return self.conn.rpcError(id, -32602, "Invalid content block");
            const kind = block.object.get("type") orelse return self.conn.rpcError(id, -32602, "Missing content type");
            if (kind != .string) return self.conn.rpcError(id, -32602, "Invalid content type");
            if (text.items.len > 0) try text.append(self.h.gpa, '\n');
            if (std.mem.eql(u8, kind.string, "text")) {
                const value = block.object.get("text") orelse return self.conn.rpcError(id, -32602, "Missing text");
                if (value != .string) return self.conn.rpcError(id, -32602, "text must be a string");
                try text.appendSlice(self.h.gpa, value.string);
            } else if (std.mem.eql(u8, kind.string, "resource_link")) {
                const name = block.object.get("name") orelse return self.conn.rpcError(id, -32602, "Missing resource name");
                const uri = block.object.get("uri") orelse return self.conn.rpcError(id, -32602, "Missing resource URI");
                if (name != .string or uri != .string or uri.string.len == 0)
                    return self.conn.rpcError(id, -32602, "Invalid resource link");
                // Represent the reference as inert data, never dereference it or
                // expand a slash command or @git: macro from its display name.
                const ref = try std.json.Stringify.valueAlloc(self.h.gpa, .{
                    .type = "resource_link",
                    .name = name.string,
                    .uri = uri.string,
                }, .{});
                defer self.h.gpa.free(ref);
                var parts = std.mem.splitSequence(u8, ref, "@git:");
                try text.appendSlice(self.h.gpa, parts.first());
                while (parts.next()) |part| {
                    try text.appendSlice(self.h.gpa, "\\u0040git:");
                    try text.appendSlice(self.h.gpa, part);
                }
            } else return self.conn.rpcError(id, -32602, "Unsupported prompt content");
        }
        if (std.mem.trim(u8, text.items, " \t\r\n").len == 0) return self.conn.rpcError(id, -32602, "Empty prompt");
        const job = try self.h.gpa.create(PromptJob);
        errdefer self.h.gpa.destroy(job);
        const job_id: JobId = switch (id) {
            .string => |v| .{ .text = try self.h.gpa.dupe(u8, v) },
            .number_string => |v| .{ .number = try self.h.gpa.dupe(u8, v) },
            .null => .null,
            else => unreachable,
        };
        errdefer switch (job_id) {
            .text, .number => |value| self.h.gpa.free(value),
            .null => {},
        };
        const session_id = try self.h.gpa.dupe(u8, self.session_id.?);
        errdefer self.h.gpa.free(session_id);
        job.* = .{
            .id = job_id,
            .session_id = session_id,
            .text = try self.h.gpa.dupe(u8, text.items),
        };
        self.interrupt.reset();
        self.mutex.lockUncancelable(self.h.io);
        self.busy = true;
        self.stop_reason = null;
        self.turn_usage = .{};
        self.mutex.unlock(self.h.io);
        self.worker = std.Thread.spawn(.{}, runPrompt, .{ self, job }) catch |err| {
            self.mutex.lockUncancelable(self.h.io);
            self.busy = false;
            self.mutex.unlock(self.h.io);
            defer job.deinit(self.h.gpa);
            self.conn.rpcError(id, -32603, @errorName(err)) catch {};
            return;
        };
    }

    fn cancel(self: *Server, params: std.json.ObjectMap) !void {
        const session = params.get("sessionId") orelse return;
        if (session != .string or self.session_id == null or !std.mem.eql(u8, session.string, self.session_id.?)) return;
        self.interrupt.trigger();
        self.mutex.lockUncancelable(self.h.io);
        self.pending.cancelAllLocked(null);
        self.condition.broadcast(self.h.io);
        self.mutex.unlock(self.h.io);
    }

    fn resolvePermission(self: *Server, id: std.json.Value, selected: ?[]const u8) void {
        if (id != .string) return;
        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        if (self.pending.resolveLocked(id.string, selected)) self.condition.broadcast(self.h.io);
    }

    fn runPrompt(self: *Server, job: *PromptJob) void {
        defer job.deinit(self.h.gpa);
        var scratch = std.heap.ArenaAllocator.init(self.h.gpa);
        defer scratch.deinit();
        const resolved = self.resolveCommand(scratch.allocator(), job.text) catch |err| {
            self.finishPrompt(job, err);
            return;
        };
        const resolved_text = resolved orelse {
            self.finishPrompt(job, .{ .handled = true, .final_text = "" });
            return;
        };
        self.mutex.lockUncancelable(self.h.io);
        self.stop_reason = null;
        self.mutex.unlock(self.h.io);
        self.h.approval = approveErased;
        self.h.approval_context = self;
        if (self.options.permissions != .deny and self.options.permission_timeout_ms > 0 and !self.h.deny_permissions) {
            self.h.setPlanApprovalCallback(self, planApprovalErased);
        }
        const installed_unsandboxed_cb = self.options.permissions != .deny and self.h.canEscalateUnsandboxedBash();
        if (installed_unsandboxed_cb) {
            self.h.setUnsandboxedBashCallback(self, requestUnsandboxedBashErased);
        }
        defer {
            self.h.approval = null;
            self.h.approval_context = null;
            self.h.setPlanApprovalCallback(null, null);
            if (installed_unsandboxed_cb) self.h.setUnsandboxedBashCallback(null, null);
        }
        // Secure mode: attach client mcpServers once approval is active. For
        // `/mcp:` prompts attach BEFORE preparePrompt() so first-turn MCP
        // commands expand; for other prompts defer until preparePrompt()
        // confirms a provider turn is needed so harness-only local commands do
        // not trigger unnecessary startup permission prompts.
        const trimmed_resolved = std.mem.trimStart(u8, resolved_text, " \t\r\n");
        const is_mcp_prompt = std.mem.startsWith(u8, trimmed_resolved, "/mcp:");
        if (is_mcp_prompt) {
            const attached = self.attachPendingSessionMcpServers() catch |err| {
                self.finishPrompt(job, err);
                return;
            };
            if (attached) {
                if (self.session_id) |sid| self.sendAvailableCommands(sid) catch {};
            }
            if (self.interrupt.isCanceled()) {
                self.finishPrompt(job, error.Canceled);
                return;
            }
        }
        const prepared = self.h.preparePrompt(scratch.allocator(), resolved_text, "acp") catch |err| {
            self.finishPrompt(job, err);
            return;
        };
        if (prepared == null) {
            // Harness expansion consumed this command without a provider turn.
            self.finishPrompt(job, .{ .handled = true, .final_text = "" });
            return;
        }
        if (!is_mcp_prompt) {
            const attached = self.attachPendingSessionMcpServers() catch |err| {
                self.finishPrompt(job, err);
                return;
            };
            if (attached) {
                if (self.session_id) |sid| self.sendAvailableCommands(sid) catch {};
            }
        }
        if (self.interrupt.isCanceled()) {
            self.finishPrompt(job, error.Canceled);
            return;
        }
        const result = if (prepared) |effective| self.h.submitPrepared(effective) else harness.SubmitResult{ .handled = true };
        self.finishPrompt(job, result);
    }

    /// The terminal response must be written before `busy` clears, otherwise a
    /// client that promptly starts the next turn can observe this response as
    /// the answer to the newer request id.
    fn finishPrompt(self: *Server, job: *PromptJob, result: anyerror!harness.SubmitResult) void {
        self.refreshPluginCommands() catch {};
        const stats_est: u64 = if (self.h.sessionStats()) |st| @intCast(st.context_tokens_estimate) else |_| 0;
        const ctx_window: u64 = self.h.selection.context_window;
        const child = self.h.subagentUsageSummary();
        const compaction = self.h.compactionUsageSummary();

        self.mutex.lockUncancelable(self.h.io);
        defer self.mutex.unlock(self.h.io);
        const aborted = self.interrupt.isCanceled();
        const reason: ?zpi.model.StopReason = self.stop_reason;
        self.turn_usage.flushActive();
        const primary = self.turn_usage.primary;
        const fallback = self.turn_usage.fallback;
        const p = primary.usage;
        const f = fallback.usage;
        const input = p.input_tokens +| f.input_tokens;
        const output = p.output_tokens +| f.output_tokens;
        const cached = p.cache_read_tokens +| f.cache_read_tokens;
        const written = p.cache_write_tokens +| f.cache_write_tokens;
        const used = if (stats_est > 0) stats_est else input +| cached +| written;
        if (self.session_usd) |prior| {
            self.session_usd = if (primary.has_unpriced or fallback.has_unpriced or child.has_unpriced or compaction.has_unpriced)
                null
            else
                prior + primary.estimated_usd + fallback.estimated_usd;
        }
        if (used > 0 or output > 0 or ctx_window > 0) {
            self.conn.update(job.session_id, schema.UsageUpdate{
                .used = used,
                .size = ctx_window,
                .cost = if (self.session_usd) |total| .{
                    .amount = total + child.estimated_usd + compaction.estimated_usd,
                    .currency = "USD",
                } else null,
            }) catch {};
        }

        const stop: schema.StopReason = if (result) |_| switch (reason orelse .stop) {
            .length => .max_tokens,
            .error_response => .refusal,
            .aborted => .cancelled,
            else => .end_turn,
        } else |err| blk: {
            if (err == error.Canceled or aborted) break :blk .cancelled;
            const message = self.h.gpa.print("Turn failed: {s}", .{@errorName(err)}) catch null;
            defer if (message) |text| self.h.gpa.free(text);
            self.conn.update(job.session_id, schema.Chunk{
                .sessionUpdate = .agent_message_chunk,
                .content = .{ .text = message orelse "Turn failed" },
            }) catch {};
            break :blk .refusal;
        };
        self.conn.respond(job.idValue(), .{
            .stopReason = if (aborted) schema.StopReason.cancelled else stop,
            ._meta = .{ .@"zpiagent.com/usage" = .{
                .inputTokens = input,
                .outputTokens = output,
                .thoughtTokens = @as(u64, 0),
                .cachedReadTokens = cached,
                .cachedWriteTokens = written,
            } },
        }) catch {};
        self.busy = false;
    }

    fn approveErased(context: ?*anyopaque, request: zpi.security.Request) anyerror!zpi.security.ApprovalOutcome {
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.approve(request);
    }

    fn waitPermission(
        self: *Server,
        cancel_token: ?zpi.model.Cancel,
        tool_call: PermissionToolCall,
        options: []const permissions.Option,
    ) permissions.Decision {
        if (self.options.permissions == .deny or self.options.permission_timeout_ms == 0) return .reject_once;
        self.mutex.lockUncancelable(self.h.io);
        if (self.eof or self.interrupt.isCanceled() or (if (cancel_token) |c| c.isCanceled() else false)) {
            self.mutex.unlock(self.h.io);
            return .cancelled;
        }
        self.request_seq += 1;
        const request_id = std.fmt.allocPrint(self.h.gpa, "perm-{d}", .{self.request_seq}) catch {
            self.mutex.unlock(self.h.io);
            return .reject_once;
        };
        defer self.h.gpa.free(request_id);

        var pending: permissions.Pending = .{
            .options = options,
            .expected_id = request_id,
            .session_seq = self.session_seq,
        };
        self.pending.registerLocked(&pending) catch {
            self.mutex.unlock(self.h.io);
            return .reject_once;
        };
        defer {
            self.pending.unregisterLocked(&pending);
            self.mutex.unlock(self.h.io);
        }

        const send_res = if (tool_call.plan_text) |plan_text|
            self.conn.request(request_id, "session/request_permission", .{
                .sessionId = self.session_id orelse "",
                .toolCall = .{
                    .toolCallId = request_id,
                    .title = tool_call.title,
                    .kind = tool_call.kind,
                    .status = tool_call.status,
                    .content = &[_]schema.ToolUpdate.Content{.{ .content = .{ .text = plan_text } }},
                    .rawInput = .{ .plan = plan_text },
                },
                .options = options,
            })
        else
            self.conn.request(request_id, "session/request_permission", .{
                .sessionId = self.session_id orelse "",
                .toolCall = .{
                    .toolCallId = request_id,
                    .title = tool_call.title,
                    .kind = tool_call.kind,
                    .status = tool_call.status,
                    .rawInput = if (tool_call.raw_input_command) |cmd| .{
                        .command = cmd,
                        .truncated = tool_call.raw_input_truncated,
                        .unsandboxed = true,
                        .scope = "one_shot",
                    } else null,
                },
                .options = options,
            });
        send_res catch return .reject_once;

        const started_ms = std.Io.Timestamp.now(self.h.io, .awake).toMilliseconds();
        while (pending.decision == null and !self.eof and !self.interrupt.isCanceled() and self.session_seq == pending.session_seq) {
            if (cancel_token) |c| if (c.isCanceled()) break;
            const elapsed_ms = std.Io.Timestamp.now(self.h.io, .awake).toMilliseconds() - started_ms;
            if (elapsed_ms >= self.options.permission_timeout_ms) break;
            const remaining_ms = @min(@as(i64, 50), self.options.permission_timeout_ms - elapsed_ms);
            self.condition.waitTimeout(self.h.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(@max(@as(i64, 1), remaining_ms)), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            };
        }
        return pending.decision orelse .cancelled;
    }

    fn approve(self: *Server, request: zpi.security.Request) !zpi.security.ApprovalOutcome {
        if (self.h.deny_permissions or self.options.permissions == .deny) return .unavailable;
        const outcome = self.waitPermission(
            null,
            .{ .title = @tagName(request.capability) },
            self.options.capabilityOptions(),
        );
        return switch (outcome) {
            .allow_once => .approved,
            .allow_always => blk: {
                self.h.addSessionGrant(request.capability) catch return .denied;
                break :blk .approved;
            },
            else => .denied,
        };
    }

    fn planApprovalErased(context: ?*anyopaque, plan: []const u8, a: std.mem.Allocator, cancel_token: ?zpi.model.Cancel) anyerror!harness.plan_tools.PlanApprovalOutcome {
        _ = a;
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.requestPlanApproval(plan, cancel_token);
    }

    fn requestPlanApproval(self: *Server, plan: []const u8, cancel_token: ?zpi.model.Cancel) !harness.plan_tools.PlanApprovalOutcome {
        if (self.h.deny_permissions or self.options.permissions == .deny or self.options.permission_timeout_ms == 0) return .unavailable;
        const outcome = self.waitPermission(
            cancel_token,
            .{ .title = "ExitPlanMode", .kind = "switch_mode", .status = "pending", .plan_text = plan },
            &plan_options,
        );
        return switch (outcome) {
            .allow_once => blk: {
                self.h.setSessionMode(.default) catch |err| return err;
                self.publishMode() catch {};
                var arena = std.heap.ArenaAllocator.init(self.h.gpa);
                defer arena.deinit();
                self.publishConfig(arena.allocator()) catch {};
                break :blk .approved;
            },
            .cancelled => .cancelled,
            else => .rejected,
        };
    }

    fn requestUnsandboxedBashErased(
        context: *anyopaque,
        a: std.mem.Allocator,
        io: std.Io,
        command: []const u8,
        cancel_token: ?zpi.model.Cancel,
    ) anyerror!bool {
        _ = io;
        const self: *Server = @ptrCast(@alignCast(context));
        if (self.options.permissions == .deny or !self.h.canEscalateUnsandboxedBash()) return false;
        if (!self.h.sandbox.isConfined()) return true;

        const preview = utf8Prefix(command, unsandboxed_command_preview_max);
        const truncated = preview.len < command.len;
        const title = try std.fmt.allocPrint(
            a,
            "Run command outside OS sandbox (one-time): {s}{s}",
            .{ preview, if (truncated) "... [truncated]" else "" },
        );
        defer a.free(title);

        const outcome = self.waitPermission(
            cancel_token,
            .{
                .title = title,
                .kind = "execute",
                .raw_input_command = preview,
                .raw_input_truncated = truncated,
            },
            &.{
                .{ .optionId = "allow_once", .name = "Allow once outside OS sandbox", .kind = .allow_once },
                .{ .optionId = "reject_once", .name = "Reject (keep sandboxed)", .kind = .reject_once },
            },
        );
        return outcome == .allow_once;
    }

    // One checklist per session. A client that omits plan still receives
    // full legacy snapshots. Only the ID-based operations require negotiation.
    fn publishPlan(self: *Server, session: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.h.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const items = try self.h.todoSnapshots(a);
        const entries = try a.alloc(schema.PlanEntry, items.len);
        var count: usize = 0;
        for (items) |item| {
            if (std.mem.eql(u8, item.status, "cancelled")) continue;
            entries[count] = .{
                .content = item.content,
                .status = std.meta.stringToEnum(@FieldType(schema.PlanEntry, "status"), item.status) orelse continue,
            };
            count += 1;
        }
        const plan_id = "zpi-todos";
        const identified = self.conn.client.?.plan_updates;
        if (count == 0) {
            if (self.last_plan_hash == null) return;
            if (identified) {
                try self.conn.update(session, schema.PlanRemoved{ .planId = plan_id });
            } else {
                try self.conn.update(session, schema.Plan{ .entries = &.{} });
            }
            self.last_plan_hash = null;
            return;
        }
        const visible = entries[0..count];
        var hash = std.hash.Wyhash.init(0);
        std.hash.autoHashStrat(&hash, visible, .DeepRecursive);
        const digest = hash.final();
        if (self.last_plan_hash == digest) return;
        if (identified) {
            try self.conn.update(session, schema.PlanUpdate{ .plan = .{ .planId = plan_id, .entries = visible } });
        } else {
            try self.conn.update(session, schema.Plan{ .entries = visible });
        }
        self.last_plan_hash = digest;
    }

    fn emitErased(context: ?*anyopaque, event: harness.Event) anyerror!void {
        const self: *Server = @ptrCast(@alignCast(context.?));
        return self.emit(event);
    }

    fn emit(self: *Server, event: harness.Event) anyerror!void {
        const session = self.session_id orelse return;
        switch (event) {
            .agent => |ev| switch (ev) {
                .provider => |provider| switch (provider) {
                    .text_delta => |text| try self.conn.update(session, schema.Chunk{ .sessionUpdate = .agent_message_chunk, .content = .{ .text = text } }),
                    .thinking_delta => |text| try self.conn.update(session, schema.Chunk{ .sessionUpdate = .agent_thought_chunk, .content = .{ .text = text } }),
                    .start => {
                        const primary = self.h.statusSummary();
                        const serving = self.h.activeServingStatus();
                        self.mutex.lockUncancelable(self.h.io);
                        defer self.mutex.unlock(self.h.io);
                        self.turn_usage.beginRequest(primary.provider, primary.model, serving.provider, serving.model, serving.api, serving.cost);
                    },
                    .usage => |u| {
                        self.mutex.lockUncancelable(self.h.io);
                        defer self.mutex.unlock(self.h.io);
                        self.turn_usage.updateActiveUsage(u);
                    },
                    .done => |reason| {
                        self.mutex.lockUncancelable(self.h.io);
                        self.stop_reason = reason;
                        self.mutex.unlock(self.h.io);
                    },
                    else => {},
                },
                .tool_start => |call| try self.conn.update(session, schema.ToolCall{
                    .toolCallId = call.id,
                    .title = call.name,
                    .name = call.name,
                    .kind = toolKind(call.name),
                    .rawInput = call.arguments,
                }),
                .tool_update => |progress| try self.conn.update(session, schema.ToolUpdate{
                    .toolCallId = progress.call.id,
                    .status = .in_progress,
                }),
                .tool_end => |ended| {
                    try self.conn.update(session, schema.ToolUpdate{
                        .toolCallId = ended.call.id,
                        .status = if (ended.result.is_error) .failed else .completed,
                        .rawOutput = ended.result.text,
                        .content = &.{.{ .content = .{ .text = ended.result.text } }},
                    });
                    if (!ended.result.is_error and std.mem.eql(u8, ended.call.name, "todo"))
                        try self.publishPlan(session);
                },
                else => {},
            },
            .hook_diagnostic => |d| {
                var buf: [160]u8 = undefined;
                const msg = std.fmt.bufPrint(&buf, "[{s} hook denied: {s}]\n", .{ d.event, d.code }) catch "[hook denied]\n";
                try self.conn.update(session, schema.Chunk{ .sessionUpdate = .agent_thought_chunk, .content = .{ .text = msg } });
            },
            else => {},
        }
    }

    fn joinWorker(self: *Server) void {
        if (self.worker) |thread| {
            thread.join();
            self.worker = null;
        }
    }
};

fn toolKind(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "ls")) return "read";
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit")) return "edit";
    if (std.mem.eql(u8, name, "grep") or std.mem.eql(u8, name, "find")) return "search";
    if (std.mem.eql(u8, name, "bash")) return "execute";
    if (std.mem.eql(u8, name, "web_fetch") or std.mem.eql(u8, name, "get_content") or std.mem.eql(u8, name, "web_search")) return "fetch";
    return "other";
}

/// Serve a dedicated Harness for one connection. The caller owns the idle
/// Harness (created with interrupt.cancel()), interrupt, streams and options.
/// On return the interrupt is triggered and all ACP workers have joined.
/// Set external_plugin_sessions when using Workers. Destroy the Harness before releasing the interrupt.
pub fn serve(h: *harness.Harness, interrupt: *zpi.model.Interrupt, reader: *std.Io.Reader, writer: *std.Io.Writer, options: Options) !void {
    try options.validate();
    if (h.plugin_count > 0 and !h.external_plugin_sessions) return error.ExpectedExternalPluginSessions;
    var server: Server = .{
        .h = h,
        .interrupt = interrupt,
        .options = options,
        .conn = .{
            .allocator = h.gpa,
            .io = h.io,
            .writer = writer,
            .agent = .{
                .name = options.agent_name,
                .version = zpi.VERSION,
                .capabilities = .{
                    .loadSession = h.session_enabled,
                    .mcpCapabilities = .{ .http = true, .sse = true },
                },
            },
        },
    };
    const previous_sink = h.sink;
    h.setSink(.{ .context = &server, .emit = Server.emitErased });
    defer h.setSink(previous_sink);
    defer {
        server.mutex.lockUncancelable(h.io);
        server.eof = true;
        server.interrupt.trigger();
        server.pending.cancelAllLocked(null);
        server.condition.broadcast(h.io);
        server.mutex.unlock(h.io);
        server.joinWorker();
        h.subagent_manager.stopAll(h.gpa, h.io);
        h.endExternalPluginSession(null);
        if (server.session_id) |session_id| h.gpa.free(session_id);
        if (server.pending_mcp_servers) |pending| h.gpa.free(pending);
    }
    try server.conn.serve(reader, &server);
}

// The CLI installs a SIGTERM handler for Workers. A blocking stdio read
// would otherwise strand them when the editor terminates an idle connection.
// Poll at the read boundary, including partial and oversized input frames.
const ShutdownReader = struct {
    interface: std.Io.Reader,
    io: std.Io,
    cancel: zpi.model.Cancel,

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ShutdownReader = @fieldParentPtr("interface", r);
        const stdin = std.Io.File.stdin();
        while (!self.cancel.isShutdown()) {
            if (!(@import("platform").process.readable(stdin, 200) catch return error.ReadFailed)) continue;
            const dst = limit.slice(try w.writableSliceGreedy(1));
            const n = stdin.readStreaming(self.io, &.{dst}) catch |err| switch (err) {
                error.EndOfStream => return error.EndOfStream,
                else => return error.ReadFailed,
            };
            w.advance(n);
            return n;
        }
        return error.EndOfStream;
    }
};

pub fn run(h: *harness.Harness, interrupt: *zpi.model.Interrupt, options: Options) !void {
    var in_buf: [8192]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(h.io, &in_buf);
    var stdout = std.Io.File.stdout().writerStreaming(h.io, &out_buf);
    if (@import("builtin").os.tag != .windows and h.plugin_count != 0) {
        var reader: ShutdownReader = .{
            .interface = .{ .vtable = &.{ .stream = ShutdownReader.stream }, .buffer = &in_buf, .seek = 0, .end = 0 },
            .io = h.io,
            .cancel = h.runtime.cancel orelse interrupt.cancel(),
        };
        return serve(h, interrupt, &reader.interface, &stdout.interface, options);
    }
    try serve(h, interrupt, &stdin.interface, &stdout.interface, options);
}

test "ACP tool kinds" {
    try std.testing.expectEqualStrings("edit", toolKind("edit"));
    try std.testing.expectEqualStrings("execute", toolKind("bash"));
    try std.testing.expectEqualStrings("other", toolKind("subagent"));
}

test "ACP utf8Prefix never splits multibyte UTF-8 characters" {
    // '中' is 3 bytes (e4 b8 ad); cutting at 2 or 4 bytes must step back to valid boundary.
    const s = "a中文b"; // bytes: [a](1) [中](3) [文](3) [b](1) = 8 bytes
    try std.testing.expectEqualStrings("a", utf8Prefix(s, 1));
    try std.testing.expectEqualStrings("a", utf8Prefix(s, 2));
    try std.testing.expectEqualStrings("a", utf8Prefix(s, 3));
    try std.testing.expectEqualStrings("a中", utf8Prefix(s, 4));
    try std.testing.expectEqualStrings("a中", utf8Prefix(s, 5));
    try std.testing.expectEqualStrings("a中", utf8Prefix(s, 6));
    try std.testing.expectEqualStrings("a中文", utf8Prefix(s, 7));
    try std.testing.expectEqualStrings(s, utf8Prefix(s, 8));
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8Prefix(s, 5)));
}

test "embedded ACP identity and permission limits" {
    try std.testing.expectError(error.InvalidAgentName, (Options{ .agent_name = "" }).validate());
    const options: Options = .{ .permissions = .once_only };
    try std.testing.expectEqual(2, options.capabilityOptions().len);
    for (options.capabilityOptions()) |option| try std.testing.expect(option.kind == .allow_once or option.kind == .reject_once);
    try std.testing.expectEqual(0, (Options{ .permissions = .deny }).capabilityOptions().len);
}

test "ACP plan approval options resolve strictly by optionId and fail closed on capability IDs" {
    var reg: permissions.Registry = .{};
    var entry_cap_id: permissions.Pending = .{
        .expected_id = "perm-plan-cap",
        .session_seq = 1,
        .options = &plan_options,
    };
    try reg.registerLocked(&entry_cap_id);
    defer reg.unregisterLocked(&entry_cap_id);
    // Capability option IDs are not offered on plan approval and must fail closed.
    try std.testing.expect(reg.resolveLocked("perm-plan-cap", "allow_once"));
    try std.testing.expectEqual(permissions.Decision.reject_once, entry_cap_id.decision.?);

    var entry_always_id: permissions.Pending = .{
        .expected_id = "perm-plan-always",
        .session_seq = 1,
        .options = &plan_options,
    };
    try reg.registerLocked(&entry_always_id);
    defer reg.unregisterLocked(&entry_always_id);
    try std.testing.expect(reg.resolveLocked("perm-plan-always", "allow_always"));
    try std.testing.expectEqual(permissions.Decision.reject_once, entry_always_id.decision.?);

    var entry_approve: permissions.Pending = .{
        .expected_id = "perm-plan-ok",
        .session_seq = 1,
        .options = &plan_options,
    };
    try reg.registerLocked(&entry_approve);
    defer reg.unregisterLocked(&entry_approve);
    try std.testing.expect(reg.resolveLocked("perm-plan-ok", "plan_approve"));
    try std.testing.expectEqual(permissions.Decision.allow_once, entry_approve.decision.?);

    var entry_reject: permissions.Pending = .{
        .expected_id = "perm-plan-no",
        .session_seq = 1,
        .options = &plan_options,
    };
    try reg.registerLocked(&entry_reject);
    defer reg.unregisterLocked(&entry_reject);
    try std.testing.expect(reg.resolveLocked("perm-plan-no", "plan_reject"));
    try std.testing.expectEqual(permissions.Decision.reject_once, entry_reject.decision.?);
}

test "embedded ACP server reserves plugin commands without a worker" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var interrupt = try zpi.model.Interrupt.init();
    defer interrupt.deinit(io);
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const h = try harness.Harness.create(a, io, &env, .{
        .host_cwd = cwd,
        .no_session = true,
        .no_skills = true,
        .no_tools = true,
        .no_prompt_templates = true,
        .cancel_token = interrupt.cancel(),
    }, null);
    defer h.deinit();
    var input = std.Io.Writer.Allocating.init(a);
    defer input.deinit();
    var peer: sdk.Connection = .{ .allocator = a, .io = io, .writer = &input.writer, .agent = .{ .name = "fixture", .version = "1" } };
    try peer.request("init", "initialize", .{ .protocolVersion = 1, .clientCapabilities = .{ .plan = struct {}{} } });
    try peer.request("new", "session/new", .{ .cwd = cwd, .mcpServers = [_]std.json.Value{} });
    try peer.request("local", "session/prompt", .{
        .sessionId = "zpi-1",
        .prompt = &.{.{ .type = "text", .text = "/plugin:missing:info demo" }},
    });
    var reader = std.Io.Reader.fixed(input.written());
    var output = std.Io.Writer.Allocating.init(a);
    defer output.deinit();
    try serve(h, &interrupt, &reader, &output.writer, .{
        .agent_name = "test-host",
    });
    try std.testing.expect(h.sink == null);
    try std.testing.expect(interrupt.isCanceled());
    for ([_][]const u8{ "test-host", "Unknown plugin command.", "\"id\":\"local\"" }) |part| {
        if (std.mem.indexOf(u8, output.written(), part) == null) {
            std.debug.print("Missing {s} in ACP transcript\n", .{part});
            return error.MissingAcpOutput;
        }
    }
}
