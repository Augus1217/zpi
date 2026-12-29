//! Borrowed ACP v1 payloads. Serialize before releasing the source data.
const std = @import("std");

pub const ConfigSelectOption = struct {
    value: []const u8,
    name: []const u8,
};

pub const ConfigOption = struct {
    id: []const u8,
    name: []const u8,
    category: []const u8,
    type: []const u8 = "select",
    currentValue: []const u8,
    options: []const ConfigSelectOption,
};

pub const SessionMode = struct {
    id: []const u8,
    name: []const u8,
    description: ?[]const u8 = null,
};

pub const SessionModeState = struct {
    currentModeId: []const u8,
    availableModes: []const SessionMode,
};

pub const AvailableCommand = struct {
    name: []const u8,
    description: []const u8,
};

pub const StopReason = enum { end_turn, max_tokens, max_turn_requests, refusal, cancelled };

pub const Text = struct {
    type: enum { text } = .text,
    text: []const u8,
};

pub const Chunk = struct {
    sessionUpdate: enum { user_message_chunk, agent_message_chunk, agent_thought_chunk },
    content: Text,
    messageId: ?[]const u8 = null,
};

pub const ConfigUpdate = struct {
    sessionUpdate: enum { config_option_update } = .config_option_update,
    configOptions: []const ConfigOption,
};

pub const ToolCall = struct {
    sessionUpdate: enum { tool_call } = .tool_call,
    toolCallId: []const u8,
    title: []const u8,
    name: ?[]const u8 = null,
    kind: []const u8,
    status: enum { pending, in_progress } = .pending,
    rawInput: ?std.json.Value = null,
};

pub const ToolUpdate = struct {
    sessionUpdate: enum { tool_call_update } = .tool_call_update,
    toolCallId: []const u8,
    status: enum { in_progress, completed, failed },
    title: ?[]const u8 = null,
    rawOutput: ?[]const u8 = null,
    content: ?[]const Content = null,

    pub const Content = struct {
        type: enum { content } = .content,
        content: Text,
    };
};

pub const PlanEntry = struct {
    content: []const u8,
    priority: enum { high, medium, low } = .medium,
    status: enum { pending, in_progress, completed },
};

pub const Plan = struct {
    sessionUpdate: enum { plan } = .plan,
    entries: []const PlanEntry,
};

pub const PlanUpdate = struct {
    sessionUpdate: enum { plan_update } = .plan_update,
    plan: struct {
        type: enum { items } = .items,
        planId: []const u8,
        entries: []const PlanEntry,
    },
};

pub const PlanRemoved = struct {
    sessionUpdate: enum { plan_removed } = .plan_removed,
    planId: []const u8,
};

pub const UsageUpdate = struct {
    sessionUpdate: enum { usage_update } = .usage_update,
    used: u64,
    size: u64,
    cost: ?struct { amount: f64, currency: []const u8 } = null,
};

test "wire tags and optional fields match ACP v1" {
    const json = try std.json.Stringify.valueAlloc(std.testing.allocator, Chunk{
        .sessionUpdate = .agent_message_chunk,
        .content = .{ .text = "hi" },
    }, .{ .emit_null_optional_fields = false });
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        \\{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hi"}}
    , json);
}
