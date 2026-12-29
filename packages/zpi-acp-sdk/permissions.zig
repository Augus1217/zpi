//! Bounded ACP permission correlation. The owner supplies locking and deadlines.
const std = @import("std");

pub const max_pending = 32;
pub const Option = struct {
    optionId: []const u8,
    name: []const u8,
    kind: enum { allow_once, allow_always, reject_once, reject_always },
};

pub const Decision = enum { allow_once, allow_always, reject_once, reject_always, cancelled };

/// Borrowed by Registry until unregisterLocked. The request ID and options
/// must remain valid and immutable for that entire interval.
pub const Pending = struct {
    expected_id: []const u8,
    session_seq: u64,
    options: []const Option,
    decision: ?Decision = null,

    fn select(self: Pending, selected: ?[]const u8) Decision {
        const id = selected orelse return .cancelled;
        for (self.options) |option| {
            if (std.mem.eql(u8, option.optionId, id)) return switch (option.kind) {
                .allow_once => .allow_once,
                .allow_always => .allow_always,
                .reject_once => .reject_once,
                .reject_always => .reject_always,
            };
        }
        return .reject_once;
    }
};

/// Returns a borrowed ID only for a selected outcome. Cancellation, malformed
/// replies and protocol errors must never grant permission.
pub fn selectedOption(result: std.json.ObjectMap) ?[]const u8 {
    const outcome = result.get("outcome") orelse return null;
    if (outcome != .object) return null;
    const kind = outcome.object.get("outcome") orelse return null;
    if (kind != .string or !std.mem.eql(u8, kind.string, "selected")) return null;
    const id = outcome.object.get("optionId") orelse return null;
    return if (id == .string) id.string else null;
}

/// Hold the same mutex for every operation and while inspecting a decision.
pub const Registry = struct {
    slots: [max_pending]?*Pending = @splat(null),

    pub fn registerLocked(self: *Registry, entry: *Pending) !void {
        if (entry.expected_id.len == 0 or entry.decision != null) return error.InvalidPermissionRequest;
        if (entry.options.len == 0 or entry.options.len > 32) return error.InvalidPermissionOptions;
        for (entry.options, 0..) |option, i| {
            if (option.optionId.len == 0) return error.InvalidPermissionOptions;
            for (entry.options[0..i]) |other| {
                if (std.mem.eql(u8, other.optionId, option.optionId)) return error.InvalidPermissionOptions;
            }
        }
        var free: ?usize = null;
        for (self.slots, 0..) |slot, i| {
            if (slot) |existing| {
                if (std.mem.eql(u8, existing.expected_id, entry.expected_id)) return error.DuplicatePermissionId;
            } else free = i;
        }
        self.slots[free orelse return error.TooManyPendingPermissions] = entry;
    }

    pub fn unregisterLocked(self: *Registry, entry: *Pending) void {
        for (&self.slots) |*slot| {
            if (slot.* == entry) {
                slot.* = null;
                return;
            }
        }
    }

    /// Only an ID offered on this exact request can grant permission.
    pub fn resolveLocked(self: *Registry, request_id: []const u8, selected: ?[]const u8) bool {
        for (self.slots) |slot| {
            const entry = slot orelse continue;
            if (!std.mem.eql(u8, entry.expected_id, request_id)) continue;
            if (entry.decision != null) return false;
            entry.decision = entry.select(selected);
            return true;
        }
        return false;
    }

    pub fn cancelAllLocked(self: *Registry, session_seq_filter: ?u64) void {
        for (self.slots) |slot| {
            const entry = slot orelse continue;
            if (session_seq_filter) |seq| {
                if (entry.session_seq != seq) continue;
            }
            if (entry.decision == null) entry.decision = .cancelled;
        }
    }
};

test "ACP Registry resolves concurrent out-of-order requests, enforces allowed options, and isolates sessions" {
    const io = std.testing.io;
    var reg: Registry = .{};
    var mutex: std.Io.Mutex = .init;
    var cond: std.Io.Condition = .init;

    const WaiterCtx = struct {
        io: std.Io,
        reg: *Registry,
        mutex: *std.Io.Mutex,
        cond: *std.Io.Condition,
        entry: *Pending,
        registered: *std.atomic.Value(u32),
        outcome: Decision = .cancelled,
        fn run(ctx: *@This()) void {
            ctx.mutex.lockUncancelable(ctx.io);
            defer ctx.mutex.unlock(ctx.io);
            ctx.reg.registerLocked(ctx.entry) catch unreachable;
            defer ctx.reg.unregisterLocked(ctx.entry);
            _ = ctx.registered.fetchAdd(1, .release);
            ctx.cond.broadcast(ctx.io);
            while (ctx.entry.decision == null) {
                ctx.cond.waitTimeout(ctx.io, ctx.mutex, .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } }) catch {};
            }
            ctx.outcome = ctx.entry.decision.?;
        }
    };

    const choices = [_]Option{
        .{ .optionId = "allow_once", .kind = .allow_once, .name = "Once" },
        .{ .optionId = "allow_always", .kind = .allow_always, .name = "Always" },
    };
    var e1: Pending = .{ .expected_id = "perm-1", .session_seq = 1, .options = &choices };
    var e2: Pending = .{ .expected_id = "perm-2", .session_seq = 1, .options = choices[0..1] };
    var registered = std.atomic.Value(u32).init(0);
    var w1: WaiterCtx = .{ .io = io, .reg = &reg, .mutex = &mutex, .cond = &cond, .entry = &e1, .registered = &registered };
    var w2: WaiterCtx = .{ .io = io, .reg = &reg, .mutex = &mutex, .cond = &cond, .entry = &e2, .registered = &registered };

    const t1 = try std.Thread.spawn(.{}, WaiterCtx.run, .{&w1});
    const t2 = try std.Thread.spawn(.{}, WaiterCtx.run, .{&w2});

    mutex.lockUncancelable(io);
    while (registered.load(.acquire) < 2) {
        cond.waitTimeout(io, &mutex, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
    }
    // Unknown ID does nothing.
    try std.testing.expect(!reg.resolveLocked("perm-999", "allow_once"));
    // Resolve out-of-order: perm-2 with disallowed allow_always -> fails closed to reject_once.
    try std.testing.expect(reg.resolveLocked("perm-2", "allow_always"));
    // Duplicate reply to perm-2 is ignored.
    try std.testing.expect(!reg.resolveLocked("perm-2", "allow_once"));
    // Resolve perm-1 with allow_always (allowed).
    try std.testing.expect(reg.resolveLocked("perm-1", "allow_always"));
    cond.broadcast(io);
    mutex.unlock(io);

    t1.join();
    t2.join();
    try std.testing.expectEqual(Decision.allow_always, w1.outcome);
    try std.testing.expectEqual(Decision.reject_once, w2.outcome);

    // Session-scoped cancellation leaves newer sessions intact.
    var s1: Pending = .{ .expected_id = "perm-s1", .session_seq = 1, .options = &choices };
    var s2: Pending = .{ .expected_id = "perm-s2", .session_seq = 2, .options = &choices };
    try reg.registerLocked(&s1);
    try reg.registerLocked(&s2);
    reg.cancelAllLocked(1);
    try std.testing.expectEqual(Decision.cancelled, s1.decision.?);
    try std.testing.expect(s2.decision == null);
    reg.cancelAllLocked(null);
    try std.testing.expectEqual(Decision.cancelled, s2.decision.?);
    reg.unregisterLocked(&s1);
    reg.unregisterLocked(&s2);
}

test "custom option IDs, duplicate entries, cancellation and registry limits" {
    var reg: Registry = .{};
    const choices = [_]Option{
        .{ .optionId = "custom_yes", .kind = .allow_once, .name = "Yes" },
        .{ .optionId = "allow_once", .kind = .reject_once, .name = "No" },
    };
    var ids: [max_pending + 1][16]u8 = undefined;
    var entries: [max_pending + 1]Pending = undefined;
    for (&entries, &ids, 0..) |*entry, *buf, i| {
        entry.* = .{ .expected_id = try std.fmt.bufPrint(buf, "id-{d}", .{i}), .session_seq = 1, .options = &choices };
        if (i < max_pending) try reg.registerLocked(entry);
    }
    try std.testing.expectError(error.TooManyPendingPermissions, reg.registerLocked(&entries[max_pending]));
    try std.testing.expectError(error.DuplicatePermissionId, reg.registerLocked(&entries[0]));
    try std.testing.expect(reg.resolveLocked("id-0", "custom_yes"));
    try std.testing.expectEqual(Decision.allow_once, entries[0].decision.?);
    try std.testing.expect(reg.resolveLocked("id-1", "allow_once"));
    try std.testing.expectEqual(Decision.reject_once, entries[1].decision.?);
    reg.unregisterLocked(&entries[0]);
    try std.testing.expect(!reg.resolveLocked("id-0", "custom_yes"));
    try reg.registerLocked(&entries[max_pending]);
    reg.cancelAllLocked(null);
    try std.testing.expect(!reg.resolveLocked("id-2", "custom_yes"));
    try std.testing.expectEqual(Decision.cancelled, entries[max_pending].decision.?);
}
