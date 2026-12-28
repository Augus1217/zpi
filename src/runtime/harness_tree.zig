//! Session tree inspection, pagination, and branch navigation helpers for Harness.
const std = @import("std");
const zpi = @import("zpi");
const agent = zpi.agent;

pub const TreeEntryView = struct {
    id: []const u8,
    parent_id: ?[]const u8,
    role: []const u8,
    preview: []const u8,
    depth: usize,
    is_user_message: bool,
    full_text: []const u8,
};

pub const TreeListEntry = struct {
    id: []const u8,
    parent_id: ?[]const u8,
    label: []const u8,
    preview: []const u8,
    is_active: bool,
};

pub const TreePage = struct {
    active: []const u8,
    entries: []TreeListEntry,
    earlier_id: ?[]const u8,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *TreePage) void {
        self.allocator.free(self.entries);
        self.* = undefined;
    }
};

pub const TreeCommandResult = union(enum) {
    list: TreePage,
    already_active,
    branched: struct {
        target: []const u8,
        summarized: bool,
    },
};

pub const BranchSummaryCapture = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    reason: ?zpi.model.StopReason = null,
    usage: zpi.model.Usage = .{},

    pub fn emit(context: *anyopaque, event: zpi.model.Event) anyerror!void {
        const self: *BranchSummaryCapture = @ptrCast(@alignCast(context));
        switch (event) {
            .text_delta => |text| {
                if (text.len > 64 * 1024 - self.text.items.len) return error.BranchSummaryTooLarge;
                try self.text.appendSlice(self.allocator, text);
            },
            .usage => |u| self.usage = u,
            .tool_call_start, .tool_call_delta, .tool_call_end => return error.BranchSummaryFailed,
            .done => |reason| self.reason = reason,
            else => {},
        }
    }
};

pub fn firstMessageText(message: zpi.model.Message) []const u8 {
    for (message.content) |part| switch (part) {
        .text => |text| if (text.len > 0) return text,
        .image => return "[image]",
        .tool_call => |call| return call.name,
        .thinking => {},
    };
    return "";
}

pub fn entryAt(store: *const zpi.session.Store, index: usize) TreeEntryView {
    const entry = store.entries.items[index];
    var depth: usize = 0;
    var parent = entry.parent_id;
    while (depth < 4) : (depth += 1) {
        const parent_index = store.entryIndex(parent orelse break) orelse break;
        parent = store.entries.items[parent_index].parent_id;
    }
    const text = if (entry.branch_summary) |summary|
        summary.summary
    else if (entry.compaction) |compacted_entry|
        compacted_entry.summary
    else
        firstMessageText(entry.message);
    return .{
        .id = entry.id,
        .parent_id = entry.parent_id,
        .role = if (entry.branch_summary != null) "branch_summary" else if (entry.compaction != null) "compaction" else @tagName(entry.message.role),
        .preview = text,
        .depth = @min(depth, 4),
        .is_user_message = entry.branch_summary == null and entry.compaction == null and entry.message.role == .user,
        .full_text = text,
    };
}

pub fn page(gpa: std.mem.Allocator, store: *const zpi.session.Store, end_index: usize) !TreePage {
    const entries = store.entries.items;
    const bounded_end = @min(end_index, entries.len);
    const start = bounded_end -| 50;
    const active = store.active_leaf orelse "root";
    const items = try gpa.alloc(TreeListEntry, bounded_end - start);
    for (entries[start..bounded_end], items) |entry, *out| {
        const label = if (entry.branch_summary != null) "branch_summary" else if (entry.compaction != null) "compaction" else @tagName(entry.message.role);
        const text = if (entry.branch_summary) |summary| summary.summary else if (entry.compaction) |c| c.summary else firstMessageText(entry.message);
        var length = @min(std.mem.indexOfAny(u8, text, "\r\n\t") orelse text.len, 72);
        while (length > 0 and length < text.len and (text[length] & 0xc0) == 0x80) length -= 1;
        out.* = .{
            .id = entry.id,
            .parent_id = entry.parent_id,
            .label = label,
            .preview = text[0..length],
            .is_active = std.mem.eql(u8, entry.id, active),
        };
    }
    return .{
        .active = active,
        .entries = items,
        .earlier_id = if (start > 0) entries[start].id else null,
        .allocator = gpa,
    };
}

pub const PreparedBranch = struct {
    target_id: []const u8 = "",
    already_active: bool = false,
    staged: ?agent.Agent = null,
    summary: ?[]u8 = null,

    pub fn deinit(self: *PreparedBranch, gpa: std.mem.Allocator) void {
        if (self.summary) |text| gpa.free(text);
        if (self.staged) |*s| s.deinit();
        self.* = undefined;
    }

    pub fn commit(self: *PreparedBranch, harness_ptr: anytype) !TreeCommandResult {
        if (self.already_active) return .already_active;
        if (harness_ptr.runtime.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;
        const active_target = if (self.summary) |text|
            try harness_ptr.store.branchWithSummary(self.target_id, text)
        else blk: {
            try harness_ptr.store.branch(self.target_id);
            break :blk self.target_id;
        };
        _ = active_target;
        const staged = &(self.staged.?);
        std.mem.swap(@TypeOf(staged.messages), &harness_ptr.runtime.messages, &staged.messages);
        std.mem.swap(std.heap.ArenaAllocator, &harness_ptr.runtime.arena, &staged.arena);
        harness_ptr.runtime.unresolved_tools = false;
        harness_ptr.usage_anchor = null;
        return .{ .branched = .{
            .target = harness_ptr.store.entries.items[harness_ptr.store.entryIndex(self.target_id).?].id,
            .summarized = self.summary != null,
        } };
    }
};

/// Validate branch target, stage projected history, reconcile tool calls, and
/// generate optional branch summary without mutating `self.store` or `self.runtime`.
pub fn prepareBranch(self: anytype, target: []const u8, summarize: bool, loadStoredMessagesFn: anytype) !PreparedBranch {
    const index = self.store.entryIndex(target) orelse return error.UnknownSessionEntry;
    if (self.store.failed or self.runtime.commit_failed) return error.SessionWriteFailed;
    const stable_target = self.store.entries.items[index].id;
    if (self.store.active_leaf) |id| {
        if (std.mem.eql(u8, id, stable_target)) {
            return .{ .target_id = stable_target, .already_active = true };
        }
    }

    const projected = try self.store.projectedPathFrom(self.gpa, stable_target);
    defer self.gpa.free(projected);
    var staged = agent.Agent.init(self.gpa, self.io, self.provider, self.enabled_tools, self.runtime.cwd);
    staged.timing = self.runtime.timing;
    if (self.max_turns_override) |limit| staged.max_turns = limit;
    var staged_moved = false;
    defer if (!staged_moved) staged.deinit();
    try loadStoredMessagesFn(&staged, projected);
    const Guard = struct {
        fn reject(_: *anyopaque, _: agent.Event) anyerror!void {
            return error.IncompleteBranchToolBatch;
        }
    };
    try staged.reconcile(.{ .context = self, .emit = Guard.reject });

    const summary = if (summarize) blk: {
        const departed = try self.store.departedPath(self.gpa, stable_target);
        defer self.gpa.free(departed);
        break :blk try self.summarizeBranch(departed);
    } else null;
    var summary_moved = false;
    defer if (!summary_moved) if (summary) |text| self.gpa.free(text);
    if (summary) |text| {
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        try staged.append(try zpi.session.branchSummaryMessage(scratch.allocator(), text));
    }
    try self.attachSkills(&staged);
    if (self.runtime.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;

    staged_moved = true;
    summary_moved = true;
    return .{
        .target_id = stable_target,
        .already_active = false,
        .staged = staged,
        .summary = summary,
    };
}

pub fn runCommand(self: anytype, args: []const u8, loadStoredMessagesFn: anytype) !TreeCommandResult {
    var words = std.mem.tokenizeAny(u8, args, " \t\r\n");
    const first = words.next() orelse "--list";
    if (std.mem.eql(u8, first, "--list")) {
        if (words.next() != null) return error.InvalidTreeArguments;
        return .{ .list = try self.treePage(self.store.entries.items.len) };
    }
    const older = std.mem.eql(u8, first, "--older");
    const summarize = std.mem.eql(u8, first, "--summary");
    const target = if (older or summarize) words.next() orelse return error.InvalidTreeArguments else first;
    if (words.next() != null) return error.InvalidTreeArguments;
    const index = self.store.entryIndex(target) orelse return error.UnknownSessionEntry;
    if (older) return .{ .list = try self.treePage(index) };

    var prepared = try prepareBranch(self, target, summarize, loadStoredMessagesFn);
    defer prepared.deinit(self.gpa);
    return prepared.commit(self);
}
