//! Export, history summary, git diff, and checkpoint `/rewind` helpers for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const checkpoint = @import("checkpoint.zig");
const harness_hooks = @import("harness_hooks.zig");
const harness_callbacks = @import("harness_callbacks.zig");
const harness_tree = @import("harness_tree.zig");
const harness_mod = @import("harness.zig");
const Harness = harness_mod.Harness;

/// Export the complete active branch (including messages before compaction) to Markdown.
pub fn exportMarkdown(self: *Harness, allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
    if (self.session_mode != .default) return error.HostCommandBlockedByMode;
    const trimmed = std.mem.trim(u8, raw_path, " \t\r\n");
    const rel_or_abs = if (trimmed.len > 0) trimmed else "zpi-session-export.md";
    if (std.mem.indexOfScalar(u8, rel_or_abs, 0) != null or !std.unicode.utf8ValidateSlice(rel_or_abs)) return error.InvalidPath;
    const target_path = try std.fs.path.resolveAlloc(allocator, &.{ self.cwd, rel_or_abs });
    errdefer allocator.free(target_path);

    if (self.security_policy.mode == .secure) {
        const auth = try self.authorizeTarget(.filesystem_write, .builtin_tool, .path, target_path, null);
        if (!auth.result.allowed()) return error.CapabilityDenied;
    }
    const entries = try self.store.activePath(allocator);
    defer allocator.free(entries);
    const md_text = try harness_hooks.renderSessionMarkdown(allocator, self.selection.provider, self.selection.model, self.cwd, self.store.file_path, entries);
    defer allocator.free(md_text);
    if (std.fs.path.dirname(target_path)) |dir| {
        std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
    }
    try std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = target_path, .data = md_text });
    return target_path;
}

/// Format a full active-branch history summary (including pre-compaction turns).
pub fn formatHistorySummary(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
    const entries = try self.store.activePath(allocator);
    defer allocator.free(entries);
    return harness_hooks.formatHistorySummary(allocator, entries, raw_arg);
}

/// Run `git diff` (optionally `--staged` or `--stat`) in the workspace.
pub fn gitDiff(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
    if (self.session_mode != .default) return error.HostCommandBlockedByMode;
    const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
    const staged = std.mem.eql(u8, trimmed, "--staged") or std.mem.eql(u8, trimmed, "--cached");
    const stat_only = std.mem.eql(u8, trimmed, "--stat");
    const cmd: []const u8 = if (staged)
        "git diff --staged"
    else if (stat_only)
        "git status -sb && echo && git diff --stat"
    else
        "git diff";
    if (self.security_policy.mode == .secure) {
        const auth = try self.authorizeTarget(.process_exec, .builtin_tool, .command, cmd, null);
        if (!auth.result.allowed()) return error.CapabilityDenied;
    }
    const res = try harness_callbacks.runShellHookCommand(self, allocator, .{ .command = cmd, .timeout_ms = 10_000 }, "");
    defer allocator.free(res.output);
    if (res.exit_code != 0) {
        const msg = std.mem.trim(u8, res.output, " \t\r\n");
        return std.fmt.allocPrint(allocator, "git diff failed: {s}", .{if (msg.len > 0) msg else "not a git repository"});
    }
    if (std.mem.trim(u8, res.output, " \t\r\n").len == 0) {
        return allocator.dupe(u8, if (staged) "(no staged changes)" else "(working tree clean — no unstaged diff)");
    }
    return allocator.dupe(u8, res.output);
}

fn checkpointLeafExists(ctx: *const anyopaque, leaf_id: []const u8) bool {
    const store: *const zpi.session.Store = @ptrCast(@alignCast(ctx));
    return store.entryIndex(leaf_id) != null;
}

pub fn lastCheckpointError(self: *Harness) ?anyerror {
    self.checkpoint_mutex.lockUncancelable(self.io);
    defer self.checkpoint_mutex.unlock(self.io);
    return self.checkpoints.last_persist_error orelse self.checkpoints.last_capture_error;
}

pub fn persistCheckpoints(self: *Harness) void {
    if (self.store.pending_create or self.store.file_inode == 0) return;
    const path = self.store.file_path orelse return;
    self.checkpoint_mutex.lockUncancelable(self.io);
    defer self.checkpoint_mutex.unlock(self.io);
    self.checkpoints.saveSidecar(self.gpa, self.io, path, self.store.file_inode, self.cwd) catch {};
}

pub fn loadPersistedCheckpoints(self: *Harness) void {
    self.checkpoint_mutex.lockUncancelable(self.io);
    defer self.checkpoint_mutex.unlock(self.io);
    if (self.store.pending_create or self.store.file_inode == 0) {
        self.checkpoints.clear(self.gpa);
        return;
    }
    const path = self.store.file_path orelse {
        self.checkpoints.clear(self.gpa);
        return;
    };
    const validator: checkpoint.LeafValidator = .{
        .context = &self.store,
        .exists = checkpointLeafExists,
    };
    self.checkpoints.loadSidecar(self.gpa, self.io, path, self.store.file_inode, self.cwd, validator) catch |err| {
        self.checkpoints.markLoadFailed(self.gpa, err);
    };
}

const RewindWriteAuth = struct {
    h: *Harness,
    fn authorize(context: *anyopaque, path: []const u8) anyerror!void {
        const self: *RewindWriteAuth = @ptrCast(@alignCast(context));
        const auth = try self.h.authorizeTarget(.filesystem_write, .system, .path, path, null);
        if (!auth.result.allowed()) return error.CapabilityDenied;
    }
};

pub fn rewind(self: *Harness, allocator: std.mem.Allocator, raw_arg: []const u8) ![]u8 {
    if (self.runtime.running) return error.AgentBusy;
    const trimmed = std.mem.trim(u8, raw_arg, " \t\r\n");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "list") or std.mem.eql(u8, trimmed, "--list")) {
        self.checkpoint_mutex.lockUncancelable(self.io);
        defer self.checkpoint_mutex.unlock(self.io);
        return self.checkpoints.formatListAlloc(allocator);
    }
    var target_id: ?usize = null;
    var also_branch = false;
    var also_summary = false;
    var keep_history = false;
    var preview_diff = false;
    var words = std.mem.tokenizeAny(u8, trimmed, " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.eql(u8, word, "diff") or std.mem.eql(u8, word, "--diff")) {
            preview_diff = true;
        } else if (std.mem.eql(u8, word, "--branch")) {
            also_branch = true;
        } else if (std.mem.eql(u8, word, "--summary")) {
            also_summary = true;
        } else if (std.mem.eql(u8, word, "--keep")) {
            keep_history = true;
        } else if (std.mem.eql(u8, word, "last")) {
            target_id = null;
        } else {
            const digits = if (word.len > 1 and word[0] == '#') word[1..] else word;
            target_id = std.fmt.parseInt(usize, digits, 10) catch return error.InvalidRewindArguments;
        }
    }
    if (also_summary and !also_branch) return error.InvalidRewindArguments;
    if (preview_diff) {
        if (also_branch or also_summary or keep_history) return error.InvalidRewindArguments;
        self.checkpoint_mutex.lockUncancelable(self.io);
        defer self.checkpoint_mutex.unlock(self.io);
        return self.checkpoints.diffAlloc(allocator, self.io, self.cwd, target_id);
    }

    // Restoring or deleting workspace files is a host-side write: block in
    // read-only/plan modes and require filesystem.write for every canonical
    // target path in secure mode (checked before any mutation).
    if (self.session_mode != .default) return error.HostCommandBlockedByMode;
    if (self.sandbox.mode == .read_only) return error.SandboxWriteDenied;
    var write_auth = RewindWriteAuth{ .h = self };
    const authorize_write: ?checkpoint.RewindPathAuthorization = if (self.security_policy.mode == .secure)
        .{ .context = &write_auth, .authorize = RewindWriteAuth.authorize }
    else
        null;

    // Prepare and validate branch navigation (and optional summary) BEFORE
    // mutating any workspace files so branch/summary errors never leave
    // disk and conversation history out of sync.
    var prepared_branch: ?harness_tree.PreparedBranch = null;
    defer if (prepared_branch) |*pb| pb.deinit(self.gpa);
    if (also_branch) {
        self.checkpoint_mutex.lockUncancelable(self.io);
        const target_leaf_opt = self.checkpoints.peekTargetLeafAlloc(self.gpa, target_id) catch |err| {
            self.checkpoint_mutex.unlock(self.io);
            return err;
        };
        self.checkpoint_mutex.unlock(self.io);
        const target_leaf = target_leaf_opt orelse return error.RewindMissingBranchLeaf;
        defer self.gpa.free(target_leaf);
        prepared_branch = try harness_tree.prepareBranch(self, target_leaf, also_summary, Harness.loadStoredMessages);
    }

    const now_ms: i64 = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
    const preserve = also_branch or keep_history;
    const persist_opt: ?checkpoint.PersistTarget = if (!self.store.pending_create and self.store.file_inode != 0)
        if (self.store.file_path) |p| .{
            .session_path = p,
            .session_inode = self.store.file_inode,
            .workspace_root = self.cwd,
        } else null
    else
        null;

    if (self.runtime.cancel) |cancel| if (cancel.isCanceled()) return error.Canceled;

    self.checkpoint_mutex.lockUncancelable(self.io);
    var summary = self.checkpoints.rewindWithOptions(self.gpa, self.io, target_id, .{
        .workspace_root = self.cwd,
        .save_safety = preserve,
        .keep_history = preserve,
        .safety_leaf = self.store.active_leaf,
        .created_at_ms = now_ms,
        .persist = persist_opt,
        .authorize_write = authorize_write,
    }) catch |err| {
        self.checkpoint_mutex.unlock(self.io);
        return err;
    };
    self.checkpoint_mutex.unlock(self.io);
    defer summary.deinit(self.gpa);

    var branched = false;
    var summarized = false;
    if (prepared_branch) |*pb| {
        const tree_res = pb.commit(self) catch |err| {
            // Compensate workspace mutations using the committed safety snapshot so disk
            // and conversation history stay consistent on cancel or session-write failure.
            if (summary.safety_id) |sid| {
                self.checkpoint_mutex.lockUncancelable(self.io);
                defer self.checkpoint_mutex.unlock(self.io);
                if (self.checkpoints.rewindWithOptions(self.gpa, self.io, sid, .{
                    .workspace_root = self.cwd,
                    .save_safety = false,
                    .keep_history = false,
                    .persist = persist_opt,
                })) |comp_sum| {
                    var comp_mut = comp_sum;
                    comp_mut.deinit(self.gpa);
                    return err;
                } else |comp_err| {
                    self.checkpoints.last_persist_error = comp_err;
                    return error.RewindBranchCommitFailed;
                }
            }
            return err;
        };
        switch (tree_res) {
            .branched => |b| {
                branched = true;
                summarized = b.summarized;
            },
            .already_active => {},
            .list => |*p| {
                var owned = p.*;
                owned.deinit();
            },
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(
        allocator,
        "[rewind: undone {d} checkpoint(s) back to #{d} — restored {d} file(s), deleted {d} new file(s)",
        .{
            summary.checkpoints_undone,
            summary.target_id,
            summary.restored_files,
            summary.deleted_files,
        },
    );
    if (branched) {
        try out.appendSlice(allocator, if (summarized) ", branched conversation (summarized)" else ", branched conversation");
    }
    if (summary.safety_id) |sid| {
        try out.print(allocator, ", safety snapshot #{d}", .{sid});
    }
    try out.appendSlice(allocator, "]\n");
    return out.toOwnedSlice(allocator);
}

test {
    std.testing.refAllDecls(@This());
}
