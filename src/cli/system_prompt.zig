//! Explicit system prompt inputs plus user-profile `SYSTEM.md` and
//! `APPEND_SYSTEM.md`; no automatic project resource discovery.
const std = @import("std");
pub const default_prompt = "You are a coding assistant. Use the available tools when needed. Read files before editing. Tool paths resolve from the working directory; do not assume a sandbox. Report results truthfully and concisely.";
pub const user_file_name = "SYSTEM.md";
pub const user_append_file_name = "APPEND_SYSTEM.md";
pub const max_bytes = 1024 * 1024;

pub const UserPrompts = struct {
    replacement: ?[]u8 = null,
    append: ?[]u8 = null,

    pub fn deinit(self: UserPrompts, a: std.mem.Allocator) void {
        if (self.replacement) |r| a.free(r);
        if (self.append) |p| a.free(p);
    }
};

/// Resolve the active user agent directory (`PI_CODING_AGENT_DIR` or
/// `$HOME/.zpi/agent`). Returns null when neither is set.
pub fn resolveAgentDir(a: std.mem.Allocator, launch_cwd: []const u8, home: ?[]const u8, agent_dir_env: ?[]const u8) !?[]u8 {
    if (agent_dir_env) |agent_dir| {
        if (agent_dir.len > 0) {
            if (std.mem.indexOfScalar(u8, agent_dir, 0) != null or !std.unicode.utf8ValidateSlice(agent_dir)) {
                return error.InvalidAgentDirectory;
            }
            if (std.mem.eql(u8, agent_dir, "~") or std.mem.startsWith(u8, agent_dir, "~/") or std.mem.startsWith(u8, agent_dir, "~\\")) {
                const user_home = home orelse return error.MissingHome;
                const expanded = if (agent_dir.len == 1)
                    try a.dupe(u8, user_home)
                else
                    try std.fs.path.join(a, &.{ user_home, agent_dir[2..] });
                defer a.free(expanded);
                return try std.fs.path.resolveAlloc(a, &.{ launch_cwd, expanded });
            }
            return try std.fs.path.resolveAlloc(a, &.{ launch_cwd, agent_dir });
        }
    }
    const user_home = home orelse return null;
    if (user_home.len == 0) return null;
    return try std.fs.path.join(a, &.{ user_home, ".zpi", "agent" });
}

fn loadOptionalFile(a: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    if (!isStatSafePath(path)) return error.InvalidSystemPrompt;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    if (stat.kind != .file) return error.SystemPromptNotRegularFile;
    if (stat.size > max_bytes) return error.SystemPromptTooLarge;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.SystemPromptTooLarge,
        else => return err,
    };
    defer a.free(bytes);
    if (bytes.len > max_bytes) return error.SystemPromptTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidSystemPrompt;
    const trimmed_bom = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    if (trimmed_bom.len == 0) return null;
    return try a.dupe(u8, trimmed_bom);
}

/// Load optional `SYSTEM.md` (base replacement) and `APPEND_SYSTEM.md`
/// (appended instructions) from the user's active agent directory.
/// Missing or empty files return null; malformed/oversized/non-regular files
/// fail closed. Project-local directories are never consulted here.
pub fn loadUserPrompts(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    home: ?[]const u8,
    agent_dir_env: ?[]const u8,
) !UserPrompts {
    const agent_dir = (try resolveAgentDir(a, launch_cwd, home, agent_dir_env)) orelse return .{};
    defer a.free(agent_dir);
    const system_path = try std.fs.path.join(a, &.{ agent_dir, user_file_name });
    defer a.free(system_path);
    const replacement = try loadOptionalFile(a, io, system_path);
    errdefer if (replacement) |r| a.free(r);
    const append_path = try std.fs.path.join(a, &.{ agent_dir, user_append_file_name });
    defer a.free(append_path);
    const append_text = try loadOptionalFile(a, io, append_path);
    return .{ .replacement = replacement, .append = append_text };
}

/// Existing paths load UTF-8 file content with BOM removal; other inputs are
/// literal text. Relative paths and `~` resolve from launch cwd and home.
pub fn resolve(a: std.mem.Allocator, io: std.Io, cwd: []const u8, home: ?[]const u8, input: []const u8) ![]u8 {
    if (input.len > max_bytes) return error.SystemPromptTooLarge;
    if (!std.unicode.utf8ValidateSlice(input) or std.mem.indexOfScalar(u8, input, 0) != null) return error.InvalidSystemPrompt;
    if (input.len == 0) return a.dupe(u8, "");
    if (std.mem.indexOfAny(u8, input, "\r\n") != null) return a.dupe(u8, input);
    const expanded = if (std.mem.eql(u8, input, "~")) try a.dupe(u8, home orelse return error.MissingHome) else if (std.mem.startsWith(u8, input, "~/") or std.mem.startsWith(u8, input, "~\\")) try std.fs.path.join(a, &.{ home orelse return error.MissingHome, input[2..] }) else try a.dupe(u8, input);
    defer a.free(expanded);
    const path = try std.fs.path.resolveAlloc(a, &.{ cwd, expanded });
    defer a.free(path);
    // Avoid calling statFile on paths exceeding POSIX PATH_MAX or NAME_MAX:
    // Zig 0.17's Linux dirStatFileLinux treats statx ENAMETOOLONG as error.Unexpected.
    if (!isStatSafePath(path)) return a.dupe(u8, input);
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NameTooLong, error.NotDir => return a.dupe(u8, input),
        else => return err,
    };
    if (stat.kind != .file) return error.SystemPromptNotRegularFile;
    if (stat.size > max_bytes) return error.SystemPromptTooLarge;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_bytes + 1)) catch |err| switch (err) {
        error.StreamTooLong => return error.SystemPromptTooLarge,
        else => return err,
    };
    defer a.free(bytes);
    if (bytes.len > max_bytes) return error.SystemPromptTooLarge;
    if (!std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidSystemPrompt;
    return a.dupe(u8, if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes);
}

/// Compose already resolved text without interpreting it as another path.
pub fn compose(a: std.mem.Allocator, base: []const u8, additions: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try append(a, &out, base);
    for (additions) |text| {
        if (text.len == 0) continue;
        if (out.items.len > 0) try append(a, &out, "\n\n");
        try append(a, &out, text);
    }
    return out.toOwnedSlice(a);
}

/// Compose the active profile's `SYSTEM.md` and `APPEND_SYSTEM.md` against
/// `base_default`, enforcing the same `max_bytes` limit across runtime and doctor.
pub fn composeProfilePrompt(a: std.mem.Allocator, base_default: []const u8, user: UserPrompts) ![]u8 {
    const base = user.replacement orelse base_default;
    if (user.append) |extra| {
        return compose(a, base, &.{extra});
    }
    return compose(a, base, &.{});
}
fn isStatSafePath(path: []const u8) bool {
    if (path.len == 0 or path.len >= std.fs.max_path_bytes) return false;
    var it = std.mem.splitScalar(u8, path, std.fs.path.sep);
    while (it.next()) |component| {
        if (component.len > 255) return false;
    }
    return true;
}

fn append(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    if (text.len > max_bytes - out.items.len) return error.SystemPromptTooLarge;
    try out.appendSlice(a, text);
}

test "explicit system prompt resolves paths and literals then composes additions" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const dir = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "instructions.md", .data = "\xef\xbb\xbf规则" });
    const from_file = try resolve(a, std.testing.io, dir, dir, "instructions.md");
    defer a.free(from_file);
    try std.testing.expectEqualStrings("规则", from_file);
    const from_home = try resolve(a, std.testing.io, dir, dir, "~/instructions.md");
    defer a.free(from_home);
    try std.testing.expectEqualStrings("规则", from_home);
    const literal = try resolve(a, std.testing.io, dir, dir, "missing.md");
    defer a.free(literal);
    try std.testing.expectEqualStrings("missing.md", literal);
    const prompt = try compose(a, "base", &.{ "first", "second" });
    defer a.free(prompt);
    try std.testing.expectEqualStrings("base\n\nfirst\n\nsecond", prompt);
    try std.testing.expectError(error.SystemPromptNotRegularFile, resolve(a, std.testing.io, dir, dir, "."));
    try std.testing.expectError(error.MissingHome, resolve(a, std.testing.io, dir, null, "~/missing.md"));
}

test "system prompts reject invalid files and excessive composed content" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const dir = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "binary", .data = "bad\x00text" });
    try std.testing.expectError(error.InvalidSystemPrompt, resolve(a, std.testing.io, dir, null, "binary"));
    const large = try a.alloc(u8, max_bytes);
    defer a.free(large);
    @memset(large, 'x');
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "large", .data = large });
    const at_limit = try resolve(a, std.testing.io, dir, null, "large");
    defer a.free(at_limit);
    try std.testing.expectEqual(max_bytes, at_limit.len);
    try std.testing.expectError(error.SystemPromptTooLarge, compose(a, "base", &.{large}));
    const oversized = try a.alloc(u8, max_bytes + 1);
    defer a.free(oversized);
    @memset(oversized, 'x');
    try std.testing.expectError(error.SystemPromptTooLarge, resolve(a, std.testing.io, dir, null, oversized));
}

test "long single-segment and multiline literal prompts bypass statFile cleanly" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const dir = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(dir);

    const long_segment = try a.alloc(u8, 320);
    defer a.free(long_segment);
    @memset(long_segment, 'a');
    const resolved_long = try resolve(a, std.testing.io, dir, null, long_segment);
    defer a.free(resolved_long);
    try std.testing.expectEqualStrings(long_segment, resolved_long);

    const schema_instruction =
        "Structured output requirement: Your FINAL response must be a single valid JSON value conforming strictly to the following JSON Schema. Output ONLY raw JSON with no surrounding prose, commentary, or markdown fences.\n\n<output-schema>\n{\"type\":\"object\",\"properties\":{\"status\":{\"type\":\"string\"}}}\n</output-schema>";
    const resolved_multiline = try resolve(a, std.testing.io, dir, null, schema_instruction);
    defer a.free(resolved_multiline);
    try std.testing.expectEqualStrings(schema_instruction, resolved_multiline);
}

test "user SYSTEM.md and APPEND_SYSTEM.md load from agent dir with validation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    // Missing directory / files return null without error.
    const empty = try loadUserPrompts(a, io, root, root, null);
    defer empty.deinit(a);
    try std.testing.expect(empty.replacement == null);
    try std.testing.expect(empty.append == null);

    // Default $HOME/.zpi/agent/SYSTEM.md and APPEND_SYSTEM.md with BOM stripping.
    try tmp.dir.createDirPath(io, ".zpi/agent");
    try tmp.dir.writeFile(io, .{ .sub_path = ".zpi/agent/SYSTEM.md", .data = "\xef\xbb\xbfCustom base prompt" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zpi/agent/APPEND_SYSTEM.md", .data = "Memory guidance" });
    const from_home = try loadUserPrompts(a, io, root, root, null);
    defer from_home.deinit(a);
    try std.testing.expectEqualStrings("Custom base prompt", from_home.replacement.?);
    try std.testing.expectEqualStrings("Memory guidance", from_home.append.?);

    // PI_CODING_AGENT_DIR overrides default path (including ~/ expansion).
    try tmp.dir.createDirPath(io, "custom-profile");
    try tmp.dir.writeFile(io, .{ .sub_path = "custom-profile/SYSTEM.md", .data = "Profile base" });
    try tmp.dir.writeFile(io, .{ .sub_path = "custom-profile/APPEND_SYSTEM.md", .data = "\xef\xbb\xbf" });
    const from_env = try loadUserPrompts(a, io, root, root, "~/custom-profile");
    defer from_env.deinit(a);
    try std.testing.expectEqualStrings("Profile base", from_env.replacement.?);
    try std.testing.expect(from_env.append == null);

    // Fail-closed validation: NUL in env, directory as SYSTEM.md, NUL in content, oversized file.
    try std.testing.expectError(error.InvalidAgentDirectory, loadUserPrompts(a, io, root, root, "bad\x00dir"));
    try tmp.dir.createDirPath(io, "bad-dir/SYSTEM.md");
    const bad_dir = try std.fs.path.join(a, &.{ root, "bad-dir" });
    defer a.free(bad_dir);
    try std.testing.expectError(error.SystemPromptNotRegularFile, loadUserPrompts(a, io, root, root, bad_dir));

    try tmp.dir.createDirPath(io, "bad-nul");
    try tmp.dir.writeFile(io, .{ .sub_path = "bad-nul/SYSTEM.md", .data = "bad\x00prompt" });
    const bad_nul = try std.fs.path.join(a, &.{ root, "bad-nul" });
    defer a.free(bad_nul);
    try std.testing.expectError(error.InvalidSystemPrompt, loadUserPrompts(a, io, root, root, bad_nul));

    try tmp.dir.createDirPath(io, "too-big");
    const huge = try a.alloc(u8, max_bytes + 1);
    defer a.free(huge);
    @memset(huge, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "too-big/APPEND_SYSTEM.md", .data = huge });
    const too_big = try std.fs.path.join(a, &.{ root, "too-big" });
    defer a.free(too_big);
    try std.testing.expectError(error.SystemPromptTooLarge, loadUserPrompts(a, io, root, root, too_big));

    // Combined size overflow: two 600 KB files and default + 1 MiB APPEND_SYSTEM.md.
    const half_plus = try a.alloc(u8, 600_000);
    defer a.free(half_plus);
    @memset(half_plus, 'b');
    try std.testing.expectError(error.SystemPromptTooLarge, composeProfilePrompt(a, default_prompt, .{
        .replacement = half_plus,
        .append = half_plus,
    }));
    const full_limit = try a.alloc(u8, max_bytes);
    defer a.free(full_limit);
    @memset(full_limit, 'c');
    try std.testing.expectError(error.SystemPromptTooLarge, composeProfilePrompt(a, default_prompt, .{
        .replacement = null,
        .append = full_limit,
    }));
}
