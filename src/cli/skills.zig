//! Bounded Agent Skills discovery (`SKILL.md`). Skills are descriptive
//! resources compatible with Zpi, Agent Skills (`.agents/skills`), Claude Code
//! (`.claude/skills`), Codex (`.codex/skills`), and OpenCode (`.opencode/skills`).
//! Discovery never executes skill files or scripts.
const std = @import("std");

pub const max_skills = 256;
const max_skill_bytes = 256 * 1024;
const max_frontmatter_bytes = 16 * 1024;
const max_depth = 32;
const max_entries = 16 * 1024;
const max_allowed_tools = 32;
const max_bundled_resources = 32;

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    path: []const u8,
    base_dir: []const u8,
    source_label: []const u8 = "user",
    explicit: bool = false,
    disable_model_invocation: bool = false,
    user_invocable: bool = true,
    argument_hint: ?[]const u8 = null,
    allowed_tools: []const []const u8 = &.{},
    license: ?[]const u8 = null,
};

pub const DiscoverOptions = struct {
    launch_cwd: []const u8,
    cwd: []const u8,
    home: ?[]const u8,
    agent_dir_env: ?[]const u8,
    settings_paths: []const []const u8 = &.{},
    explicit_paths: []const []const u8 = &.{},
    trust_project: bool = false,
    discover_external: bool = true,
    enabled: bool = true,
};

pub const PromptMode = enum { auto, full, tiered, off };
pub const EffectivePromptMode = enum { full, tiered, off };

pub const PromptOptions = struct {
    mode: PromptMode = .auto,
    tiered_threshold: u16 = 16,
    max_description_bytes: u16 = 200,
    pinned: []const []const u8 = &.{},
    disabled: []const []const u8 = &.{},
    has_search_tool: bool = false,
};

pub const PromptSummary = struct {
    effective_mode: EffectivePromptMode = .off,
    total_visible: usize = 0,
    hot_count: usize = 0,
    cold_count: usize = 0,
    has_search_tool: bool = false,
};

pub const PromptResult = struct {
    text: []u8,
    summary: PromptSummary,
};

pub const SearchHit = struct {
    index: usize,
    score: u32,
};

pub const project_skill_roots = [_]struct { rel: []const []const u8, label: []const u8 }{
    .{ .rel = &.{ ".agents", "skills" }, .label = "project:.agents" },
    .{ .rel = &.{ ".zpi", "agent", "skills" }, .label = "project:.zpi" },
    .{ .rel = &.{ ".claude", "skills" }, .label = "project:.claude" },
    .{ .rel = &.{ ".codex", "skills" }, .label = "project:.codex" },
    .{ .rel = &.{ ".opencode", "skills" }, .label = "project:.opencode" },
};

pub fn discover(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    cwd: []const u8,
    home: ?[]const u8,
    agent_dir_env: ?[]const u8,
    explicit_paths: []const []const u8,
    trust_project: bool,
    enabled: bool,
) ![]Skill {
    return discoverWithOptions(a, io, .{
        .launch_cwd = launch_cwd,
        .cwd = cwd,
        .home = home,
        .agent_dir_env = agent_dir_env,
        .explicit_paths = explicit_paths,
        .trust_project = trust_project,
        .enabled = enabled,
    });
}

pub fn discoverWithOptions(a: std.mem.Allocator, io: std.Io, opts: DiscoverOptions) ![]Skill {
    var result: std.ArrayList(Skill) = .empty;
    errdefer {
        for (result.items) |skill| freeSkill(a, skill);
        result.deinit(a);
    }
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = visited.keyIterator();
        while (it.next()) |k| a.free(k.*);
        visited.deinit(a);
    }

    var remaining: usize = max_entries;
    if (opts.enabled and opts.home != null) {
        const agents_dir = try std.fs.path.join(a, &.{ opts.home.?, ".agents", "skills" });
        defer a.free(agents_dir);
        try scanDirectory(a, io, agents_dir, "user:.agents", false, 0, &remaining, &visited, &result);
    }
    if (opts.enabled and ((opts.agent_dir_env != null and opts.agent_dir_env.?.len > 0) or opts.home != null)) {
        if (opts.agent_dir_env) |raw| if (raw.len > 0 and (!std.unicode.utf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null)) return error.InvalidSkillPath;
        const agent_dir = try resolveAgentDir(a, opts.launch_cwd, opts.home, opts.agent_dir_env);
        defer a.free(agent_dir);
        const skills_dir = try std.fs.path.join(a, &.{ agent_dir, "skills" });
        defer a.free(skills_dir);
        try scanDirectory(a, io, skills_dir, "user:.zpi", false, 0, &remaining, &visited, &result);
    }
    if (opts.enabled and opts.discover_external and opts.home != null) {
        const extra_user_roots = [_]struct { rel: []const []const u8, label: []const u8 }{
            .{ .rel = &.{ opts.home.?, ".claude", "skills" }, .label = "user:.claude" },
            .{ .rel = &.{ opts.home.?, ".codex", "skills" }, .label = "user:.codex" },
            .{ .rel = &.{ opts.home.?, ".opencode", "skills" }, .label = "user:.opencode" },
        };
        for (extra_user_roots) |root_spec| {
            const dir_path = try std.fs.path.join(a, root_spec.rel);
            defer a.free(dir_path);
            try scanDirectory(a, io, dir_path, root_spec.label, false, 0, &remaining, &visited, &result);
        }
    }
    if (opts.enabled) {
        for (opts.settings_paths) |raw| {
            if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) continue;
            if (result.items.len >= max_skills) break;
            const path = resolvePath(a, opts.launch_cwd, opts.home, raw) catch continue;
            defer a.free(path);
            const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
            if (stat.kind == .directory) {
                try scanDirectory(a, io, path, "settings", false, 0, &remaining, &visited, &result);
            } else if (stat.kind == .file and std.mem.eql(u8, std.fs.path.basename(path), "SKILL.md")) {
                try addFile(a, io, path, "settings", false, &result);
            }
        }
    }
    if (opts.enabled and opts.trust_project) {
        for (project_skill_roots) |spec| {
            var parts: [4][]const u8 = undefined;
            parts[0] = opts.cwd;
            for (spec.rel, 0..) |seg, i| parts[i + 1] = seg;
            const dir_path = try std.fs.path.join(a, parts[0 .. spec.rel.len + 1]);
            defer a.free(dir_path);
            try scanDirectory(a, io, dir_path, spec.label, false, 0, &remaining, &visited, &result);
        }
    }

    if (opts.enabled and opts.explicit_paths.len > 0) {
        var explicit_visited: std.StringHashMapUnmanaged(void) = .empty;
        defer {
            var it = explicit_visited.keyIterator();
            while (it.next()) |k| a.free(k.*);
            explicit_visited.deinit(a);
        }
        for (opts.explicit_paths) |raw| {
            if (raw.len == 0 or std.mem.indexOfScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidSkillPath;
            const path = try resolvePath(a, opts.cwd, opts.home, raw);
            defer a.free(path);
            const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound, error.NameTooLong, error.NotDir => return error.SkillPathNotFound,
                else => return err,
            };
            if (stat.kind == .directory) {
                try scanDirectory(a, io, path, "explicit", true, 0, &remaining, &explicit_visited, &result);
            } else if (stat.kind == .file) {
                if (std.mem.eql(u8, std.fs.path.basename(path), "SKILL.md")) {
                    try addFile(a, io, path, "explicit", true, &result);
                } else {
                    return error.SkillPathNotSkillFile;
                }
            } else return error.SkillPathNotSkillFile;
        }
    }
    return result.toOwnedSlice(a);
}

/// Counts `SKILL.md` files present in untrusted project skill directories
/// without loading or exposing their contents. Used for `/skills` and `zpi doctor` hints.
pub fn detectUntrustedProjectSkills(a: std.mem.Allocator, io: std.Io, cwd: []const u8) !usize {
    var visited: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var it = visited.keyIterator();
        while (it.next()) |k| a.free(k.*);
        visited.deinit(a);
    }
    var count: usize = 0;
    var remaining: usize = 2048;
    for (project_skill_roots) |spec| {
        var parts: [4][]const u8 = undefined;
        parts[0] = cwd;
        for (spec.rel, 0..) |seg, i| parts[i + 1] = seg;
        const dir_path = try std.fs.path.join(a, parts[0 .. spec.rel.len + 1]);
        defer a.free(dir_path);
        try countSkillsInDir(a, io, dir_path, 0, &remaining, &visited, &count);
    }
    return count;
}

fn countSkillsInDir(
    a: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    depth: usize,
    remaining: *usize,
    visited: *std.StringHashMapUnmanaged(void),
    count: *usize,
) !void {
    if (depth > max_depth or remaining.* == 0 or count.* >= max_skills) return;
    const canon_z = std.Io.Dir.cwd().realPathFileAlloc(io, directory, a) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return,
    };
    defer a.free(canon_z);
    if (visited.contains(canon_z)) return;
    try visited.ensureUnusedCapacity(a, 1);
    visited.putAssumeCapacity(try a.dupe(u8, canon_z), {});

    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (remaining.* > 0 and count.* < max_skills) {
        const entry = (try iterator.next(io)) orelse break;
        remaining.* -= 1;
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "node_modules")) continue;
        const child = try std.fs.path.join(a, &.{ directory, entry.name });
        defer a.free(child);
        const kind: std.Io.File.Kind = if (entry.kind == .sym_link)
            (std.Io.Dir.cwd().statFile(io, child, .{}) catch |err| switch (err) {
                error.Canceled => return err,
                else => continue,
            }).kind
        else
            entry.kind;
        if (kind == .file and std.mem.eql(u8, entry.name, "SKILL.md")) {
            count.* += 1;
        } else if (kind == .directory) {
            try countSkillsInDir(a, io, child, depth + 1, remaining, visited, count);
        }
    }
}

fn freeSkill(a: std.mem.Allocator, skill: Skill) void {
    a.free(skill.name);
    a.free(skill.description);
    a.free(skill.path);
    a.free(skill.base_dir);
    a.free(skill.source_label);
    if (skill.argument_hint) |h| a.free(h);
    for (skill.allowed_tools) |t| a.free(t);
    if (skill.allowed_tools.len > 0) a.free(skill.allowed_tools);
    if (skill.license) |l| a.free(l);
}

pub fn freeSkills(a: std.mem.Allocator, found: []Skill) void {
    for (found) |skill| freeSkill(a, skill);
    a.free(found);
}

pub fn expandCommand(a: std.mem.Allocator, io: std.Io, text: []const u8, available: []const Skill) !?[]u8 {
    if (!std.mem.startsWith(u8, text, "/skill:")) return null;
    const rest = text[7..];
    const split = std.mem.indexOfAny(u8, rest, " \t\r\n") orelse rest.len;
    const name = rest[0..split];
    const arguments = if (split < rest.len) std.mem.trim(u8, rest[split + 1 ..], " \t\r\n") else "";
    for (available) |skill| {
        if (!std.mem.eql(u8, skill.name, name)) continue;
        if (!skill.user_invocable) return null;
        // A skill can disappear between discovery and invocation. Use the
        // original command, as we do when its name is absent from the index.
        return load(a, io, skill, arguments) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.NotDir, error.InvalidSkillFile => return null,
            else => return err,
        };
    }
    return null;
}

pub fn load(a: std.mem.Allocator, io: std.Io, skill: Skill, arguments: []const u8) ![]u8 {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, skill.path, a, .limited(max_skill_bytes + 1));
    defer a.free(bytes);
    if (bytes.len > max_skill_bytes or !std.unicode.utf8ValidateSlice(bytes) or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.InvalidSkillFile;
    const content = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    const start: usize = if (std.mem.startsWith(u8, content, "---\r\n")) 5 else if (std.mem.startsWith(u8, content, "---\n")) 4 else return error.InvalidSkillFile;
    const end = std.mem.indexOf(u8, content[start..], "\n---") orelse return error.InvalidSkillFile;
    const closing_line = start + end + 1;
    const body_start = std.mem.indexOfScalarPos(u8, content, closing_line, '\n') orelse content.len;
    const raw_body = if (body_start < content.len) std.mem.trim(u8, content[body_start + 1 ..], "\r\n") else "";

    var expanded_args = false;
    const rendered_body = try renderSkillBodyAlloc(a, raw_body, skill.base_dir, arguments, &expanded_args);
    defer a.free(rendered_body);

    const bundled = try listBundledResourcesAlloc(a, io, skill.base_dir);
    defer {
        for (bundled) |item| a.free(item);
        a.free(bundled);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "<skill name=\"");
    try escapeXml(a, &out, skill.name);
    try out.appendSlice(a, "\" location=\"");
    try escapeXml(a, &out, skill.path);
    if (skill.allowed_tools.len > 0) {
        try out.appendSlice(a, "\" allowed-tools=\"");
        for (skill.allowed_tools, 0..) |tool, idx| {
            if (idx > 0) try out.appendSlice(a, ", ");
            try escapeXml(a, &out, tool);
        }
    }
    try out.appendSlice(a, "\">\nReferences are relative to ");
    try out.appendSlice(a, skill.base_dir);
    try out.appendSlice(a, ".");
    if (bundled.len > 0) {
        try out.appendSlice(a, "\nBundled files: ");
        for (bundled, 0..) |rel, idx| {
            if (idx > 0) try out.appendSlice(a, ", ");
            try out.appendSlice(a, rel);
        }
    }
    try appendBounded(a, &out, "\n\n", max_expanded_skill_bytes);
    try appendBounded(a, &out, rendered_body, max_expanded_skill_bytes);
    try appendBounded(a, &out, "\n</skill>", max_expanded_skill_bytes);
    if (!expanded_args and arguments.len > 0) {
        try appendBounded(a, &out, "\n\n", max_expanded_skill_bytes);
        try appendBounded(a, &out, arguments, max_expanded_skill_bytes);
    }
    return out.toOwnedSlice(a);
}

const max_expanded_skill_bytes: usize = 512 * 1024;

fn appendBounded(a: std.mem.Allocator, out: *std.ArrayList(u8), slice: []const u8, max_bytes: usize) !void {
    if (slice.len > max_bytes -| out.items.len) return error.SkillExpansionTooLarge;
    try out.appendSlice(a, slice);
}

fn renderSkillBodyAlloc(
    a: std.mem.Allocator,
    body: []const u8,
    base_dir: []const u8,
    arguments: []const u8,
    used_args: *bool,
) ![]u8 {
    const has_dir_var = std.mem.indexOf(u8, body, "${CLAUDE_SKILL_DIR}") != null or
        std.mem.indexOf(u8, body, "${SKILL_DIR}") != null or
        std.mem.indexOf(u8, body, "{{skill_dir}}") != null;
    const has_arg_var = std.mem.indexOf(u8, body, "$ARGUMENTS") != null or hasPositionalArg(body);
    if (!has_dir_var and !has_arg_var) return a.dupe(u8, body);

    const pos_args = if (has_arg_var) try splitShellTokensAlloc(a, arguments) else &[_][]u8{};
    defer {
        for (pos_args) |tok| a.free(tok);
        if (pos_args.len > 0) a.free(pos_args);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < body.len) {
        if (std.mem.startsWith(u8, body[i..], "${CLAUDE_SKILL_DIR}")) {
            try appendBounded(a, &out, base_dir, max_expanded_skill_bytes);
            i += "${CLAUDE_SKILL_DIR}".len;
            continue;
        }
        if (std.mem.startsWith(u8, body[i..], "${SKILL_DIR}")) {
            try appendBounded(a, &out, base_dir, max_expanded_skill_bytes);
            i += "${SKILL_DIR}".len;
            continue;
        }
        if (std.mem.startsWith(u8, body[i..], "{{skill_dir}}")) {
            try appendBounded(a, &out, base_dir, max_expanded_skill_bytes);
            i += "{{skill_dir}}".len;
            continue;
        }
        if (std.mem.startsWith(u8, body[i..], "$ARGUMENTS")) {
            used_args.* = true;
            try appendBounded(a, &out, arguments, max_expanded_skill_bytes);
            i += "$ARGUMENTS".len;
            continue;
        }
        if (body[i] == '$' and i + 1 < body.len and body[i + 1] >= '1' and body[i + 1] <= '9') {
            const after = i + 2;
            const boundary = after == body.len or !(std.ascii.isAlphanumeric(body[after]) or body[after] == '_');
            if (boundary) {
                const idx: usize = body[i + 1] - '1';
                used_args.* = true;
                if (idx < pos_args.len) try appendBounded(a, &out, pos_args[idx], max_expanded_skill_bytes);
                i += 2;
                continue;
            }
        }
        if (out.items.len >= max_expanded_skill_bytes) return error.SkillExpansionTooLarge;
        try out.append(a, body[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

fn hasPositionalArg(body: []const u8) bool {
    var i: usize = 0;
    while (i + 1 < body.len) : (i += 1) {
        if (body[i] == '$' and body[i + 1] >= '1' and body[i + 1] <= '9') {
            const after = i + 2;
            if (after == body.len or !(std.ascii.isAlphanumeric(body[after]) or body[after] == '_')) return true;
        }
    }
    return false;
}

fn splitShellTokensAlloc(a: std.mem.Allocator, input: []const u8) ![][]u8 {
    var tokens: std.ArrayList([]u8) = .empty;
    errdefer {
        for (tokens.items) |t| a.free(t);
        tokens.deinit(a);
    }
    var i: usize = 0;
    while (i < input.len and tokens.items.len < 16) {
        while (i < input.len and (input[i] == ' ' or input[i] == '\t' or input[i] == '\r' or input[i] == '\n')) : (i += 1) {}
        if (i >= input.len) break;
        var cur: std.ArrayList(u8) = .empty;
        errdefer cur.deinit(a);
        var quote: u8 = 0;
        while (i < input.len) : (i += 1) {
            const c = input[i];
            if (quote != 0) {
                if (c == '\\' and quote == '"' and i + 1 < input.len) {
                    const next = input[i + 1];
                    // Preserve leading UNC double-backslash prefix (`\\server\share`).
                    if (cur.items.len == 0 and next == '\\' and i + 2 < input.len and input[i + 2] != '\\' and input[i + 2] != '"') {
                        try cur.appendSlice(a, "\\\\");
                        i += 1;
                        continue;
                    }
                    if (next == '"' or next == '\\') {
                        i += 1;
                        try cur.append(a, next);
                        continue;
                    }
                }
                if (c == quote) {
                    quote = 0;
                    continue;
                }
                try cur.append(a, c);
            } else {
                if (c == '"' or c == '\'') {
                    quote = c;
                    continue;
                }
                if (c == ' ' or c == '\t' or c == '\r' or c == '\n') break;
                try cur.append(a, c);
            }
        }
        try tokens.ensureUnusedCapacity(a, 1);
        tokens.appendAssumeCapacity(try cur.toOwnedSlice(a));
    }
    return tokens.toOwnedSlice(a);
}

const max_bundled_entries_examined: usize = 256;

fn listBundledResourcesAlloc(a: std.mem.Allocator, io: std.Io, base_dir: []const u8) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| a.free(item);
        out.deinit(a);
    }
    var examined_remaining: usize = max_bundled_entries_examined;
    inline for (.{ "references", "scripts", "assets" }) |sub| {
        if (examined_remaining == 0 or out.items.len >= max_bundled_resources) break;
        const sub_path = try std.fs.path.join(a, &.{ base_dir, sub });
        defer a.free(sub_path);
        collectSubFiles(a, io, sub_path, sub, 0, &examined_remaining, &out) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => {},
        };
    }
    return out.toOwnedSlice(a);
}

fn collectSubFiles(
    a: std.mem.Allocator,
    io: std.Io,
    abs_dir: []const u8,
    rel_prefix: []const u8,
    depth: usize,
    examined_remaining: *usize,
    out: *std.ArrayList([]u8),
) !void {
    if (depth > 2 or out.items.len >= max_bundled_resources or examined_remaining.* == 0) return;
    var dir = std.Io.Dir.cwd().openDir(io, abs_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (out.items.len < max_bundled_resources and examined_remaining.* > 0) {
        const entry = (try it.next(io)) orelse break;
        examined_remaining.* -= 1;
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        const rel = try a.print("{s}/{s}", .{ rel_prefix, entry.name });
        if (entry.kind == .file) {
            errdefer a.free(rel);
            try out.append(a, rel);
        } else if (entry.kind == .directory) {
            defer a.free(rel);
            const child_abs = try std.fs.path.join(a, &.{ abs_dir, entry.name });
            defer a.free(child_abs);
            try collectSubFiles(a, io, child_abs, rel, depth + 1, examined_remaining, out);
        } else {
            a.free(rel);
        }
    }
}

pub fn isDisabled(skill: Skill, disabled: []const []const u8) bool {
    if (skill.disable_model_invocation) return true;
    for (disabled) |name| {
        if (std.mem.eql(u8, skill.name, name)) return true;
    }
    return false;
}

pub fn isPinned(skill: Skill, pinned: []const []const u8) bool {
    for (pinned) |name| {
        if (std.mem.eql(u8, skill.name, name)) return true;
    }
    return false;
}

pub fn isHotSkill(skill: Skill, pinned: []const []const u8) bool {
    return skill.explicit or
        isPinned(skill, pinned) or
        std.mem.startsWith(u8, skill.source_label, "project:") or
        std.mem.eql(u8, skill.source_label, "explicit");
}

pub fn classifyPrompt(skill_list: []const Skill, opts: PromptOptions) PromptSummary {
    var visible: usize = 0;
    for (skill_list) |skill| {
        if (!isDisabled(skill, opts.disabled)) visible += 1;
    }
    if (visible == 0 or opts.mode == .off) {
        return .{ .effective_mode = .off, .total_visible = visible, .hot_count = 0, .cold_count = 0, .has_search_tool = false };
    }
    const effective: EffectivePromptMode = switch (opts.mode) {
        .off => .off,
        .full => .full,
        .tiered => .tiered,
        .auto => if (visible > opts.tiered_threshold) .tiered else .full,
    };
    if (effective == .full) {
        return .{
            .effective_mode = .full,
            .total_visible = visible,
            .hot_count = visible,
            .cold_count = 0,
            .has_search_tool = false,
        };
    }
    var hot: usize = 0;
    for (skill_list) |skill| {
        if (!isDisabled(skill, opts.disabled) and isHotSkill(skill, opts.pinned)) hot += 1;
    }
    return .{
        .effective_mode = .tiered,
        .total_visible = visible,
        .hot_count = hot,
        .cold_count = visible - hot,
        .has_search_tool = opts.has_search_tool,
    };
}

pub fn formatPrompt(a: std.mem.Allocator, skill_list: []const Skill) ![]u8 {
    const res = try formatPromptWithOptions(a, skill_list, .{
        .mode = .full,
        .max_description_bytes = 0,
    });
    return res.text;
}

pub fn formatPromptWithOptions(a: std.mem.Allocator, skill_list: []const Skill, opts: PromptOptions) !PromptResult {
    const summary = classifyPrompt(skill_list, opts);
    if (summary.effective_mode == .off) {
        return .{ .text = try a.dupe(u8, ""), .summary = summary };
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    if (summary.effective_mode == .full) {
        try out.appendSlice(a, "The following skills provide specialized instructions for specific tasks.\nUse the read tool to load a skill's file when the task matches its description.\nResolve relative paths against the skill's directory (parent of SKILL.md). Use absolute paths in tool calls.\n\n<available_skills>\n");
        for (skill_list) |skill| {
            if (isDisabled(skill, opts.disabled)) continue;
            try appendSkillXml(a, &out, skill, opts.max_description_bytes);
            if (out.items.len > 1024 * 1024) return error.SkillPromptTooLarge;
        }
        try out.appendSlice(a, "</available_skills>");
        return .{ .text = try out.toOwnedSlice(a), .summary = summary };
    }

    if (opts.has_search_tool) {
        try out.appendSlice(a, "The following skills provide specialized instructions for specific tasks.\nUse the read tool to load a skill's SKILL.md when the task matches its description.\nFor skills listed under <other_skills>, call `skill_search` first to retrieve their description and file path, then load matching SKILL.md files with read.\nResolve relative paths against the skill's directory (parent of SKILL.md). Use absolute paths in tool calls.\n\n");
    } else {
        try out.appendSlice(a, "The following skills provide specialized instructions for specific tasks.\nUse the read tool to load a skill's SKILL.md when the task matches its description.\nAdditional installed skills are listed by name under <other_skills>; users can also invoke any skill directly via `/skill:<name>`.\nResolve relative paths against the skill's directory (parent of SKILL.md). Use absolute paths in tool calls.\n\n");
    }
    try out.print(a, "<available_skills mode=\"tiered\" total=\"{d}\" hot=\"{d}\" cold=\"{d}\">\n", .{
        summary.total_visible,
        summary.hot_count,
        summary.cold_count,
    });
    for (skill_list) |skill| {
        if (isDisabled(skill, opts.disabled) or !isHotSkill(skill, opts.pinned)) continue;
        try appendSkillXml(a, &out, skill, opts.max_description_bytes);
        if (out.items.len > 1024 * 1024) return error.SkillPromptTooLarge;
    }
    if (summary.cold_count > 0) {
        try out.print(a, "  <other_skills count=\"{d}\">", .{summary.cold_count});
        var first = true;
        for (skill_list) |skill| {
            if (isDisabled(skill, opts.disabled) or isHotSkill(skill, opts.pinned)) continue;
            if (!first) try out.appendSlice(a, ", ");
            first = false;
            try escapeXml(a, &out, skill.name);
            if (out.items.len > 1024 * 1024) return error.SkillPromptTooLarge;
        }
        try out.appendSlice(a, "</other_skills>\n");
    }
    try out.appendSlice(a, "</available_skills>");
    if (out.items.len > 1024 * 1024) return error.SkillPromptTooLarge;
    return .{ .text = try out.toOwnedSlice(a), .summary = summary };
}

fn appendSkillXml(a: std.mem.Allocator, out: *std.ArrayList(u8), skill: Skill, max_description_bytes: u16) !void {
    try out.appendSlice(a, "  <skill>\n    <name>");
    try escapeXml(a, out, skill.name);
    try out.appendSlice(a, "</name>\n    <description>");
    try appendTruncatedDescriptionXml(a, out, skill.description, max_description_bytes);
    try out.appendSlice(a, "</description>\n    <location>");
    try escapeXml(a, out, skill.path);
    try out.appendSlice(a, "</location>\n");
    if (skill.argument_hint) |hint| {
        try out.appendSlice(a, "    <argument-hint>");
        try escapeXml(a, out, hint);
        try out.appendSlice(a, "</argument-hint>\n");
    }
    try out.appendSlice(a, "  </skill>\n");
}

fn xmlEscapedLen(byte: u8) usize {
    return switch (byte) {
        '&' => 5,
        '<' => 4,
        '>' => 4,
        '"' => 6,
        '\'' => 6,
        else => 1,
    };
}

fn appendTruncatedDescriptionXml(a: std.mem.Allocator, out: *std.ArrayList(u8), desc: []const u8, max_bytes: u16) !void {
    if (max_bytes == 0) {
        try escapeXml(a, out, desc);
        return;
    }
    const limit: usize = @intCast(max_bytes);
    var total_escaped: usize = 0;
    for (desc) |byte| total_escaped += xmlEscapedLen(byte);
    if (total_escaped <= limit) {
        try escapeXml(a, out, desc);
        return;
    }
    const add_ellipsis = limit > 3;
    const body_budget = if (add_ellipsis) limit - 3 else limit;
    var used: usize = 0;
    var cut: usize = 0;
    while (cut < desc.len) {
        const cp_len = std.unicode.utf8ByteSequenceLength(desc[cut]) catch 1;
        const next = @min(cut + cp_len, desc.len);
        var cp_escaped: usize = 0;
        for (desc[cut..next]) |byte| cp_escaped += xmlEscapedLen(byte);
        if (used + cp_escaped > body_budget) break;
        used += cp_escaped;
        cut = next;
    }
    const clipped = std.mem.trimEnd(u8, desc[0..cut], " \t\r\n");
    try escapeXml(a, out, clipped);
    if (add_ellipsis) try out.appendSlice(a, "...");
}

pub fn searchSkillsAlloc(
    a: std.mem.Allocator,
    skill_list: []const Skill,
    disabled: []const []const u8,
    query: []const u8,
    limit_raw: usize,
) ![]SearchHit {
    const limit: usize = if (limit_raw == 0) 8 else @min(limit_raw, 32);
    const trimmed = std.mem.trim(u8, query, " \t\r\n");

    var hits: std.ArrayList(SearchHit) = .empty;
    errdefer hits.deinit(a);

    if (trimmed.len == 0) {
        for (skill_list, 0..) |skill, idx| {
            if (isDisabled(skill, disabled)) continue;
            try hits.append(a, .{ .index = idx, .score = 1 });
            if (hits.items.len >= limit) break;
        }
        return hits.toOwnedSlice(a);
    }

    var tokens: [16][]const u8 = undefined;
    var token_count: usize = 0;
    var tok_it = std.mem.tokenizeAny(u8, trimmed, " \t\r\n,;/|:");
    while (tok_it.next()) |tok| {
        if (token_count >= tokens.len) break;
        tokens[token_count] = tok;
        token_count += 1;
    }

    for (skill_list, 0..) |skill, idx| {
        if (isDisabled(skill, disabled)) continue;
        var score: u32 = 0;
        if (eqlIgnoreCaseAscii(skill.name, trimmed)) {
            score += 100;
        } else if (containsIgnoreCaseAscii(skill.name, trimmed)) {
            score += 50;
        }
        for (tokens[0..token_count]) |tok| {
            if (containsIgnoreCaseAscii(skill.name, tok)) score += 25;
            if (containsIgnoreCaseAscii(skill.description, tok)) score += 10;
            if (containsIgnoreCaseAscii(skill.source_label, tok) or
                (skill.argument_hint != null and containsIgnoreCaseAscii(skill.argument_hint.?, tok)))
            {
                score += 4;
            }
        }
        if (score > 0) {
            if (std.mem.startsWith(u8, skill.source_label, "project:") or std.mem.eql(u8, skill.source_label, "explicit")) {
                score += 2;
            }
            try hits.append(a, .{ .index = idx, .score = score });
        }
    }

    std.mem.sort(SearchHit, hits.items, {}, struct {
        fn lessThan(_: void, lhs: SearchHit, rhs: SearchHit) bool {
            if (lhs.score != rhs.score) return lhs.score > rhs.score;
            return lhs.index < rhs.index;
        }
    }.lessThan);

    if (hits.items.len > limit) {
        hits.shrinkRetainingCapacity(limit);
    }
    return hits.toOwnedSlice(a);
}

fn eqlIgnoreCaseAscii(lhs: []const u8, rhs: []const u8) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |a_byte, b_byte| {
        const la = if (a_byte < 128) std.ascii.toLower(a_byte) else a_byte;
        const lb = if (b_byte < 128) std.ascii.toLower(b_byte) else b_byte;
        if (la != lb) return false;
    }
    return true;
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const last_start = haystack.len - needle.len;
    var i: usize = 0;
    while (i <= last_start) : (i += 1) {
        if (eqlIgnoreCaseAscii(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn resolveAgentDir(a: std.mem.Allocator, cwd: []const u8, home: ?[]const u8, env: ?[]const u8) ![]u8 {
    if (env) |raw| if (raw.len > 0) return resolvePath(a, cwd, home, raw);
    if (home) |user_home| return std.fs.path.join(a, &.{ user_home, ".zpi", "agent" });
    return std.fs.path.resolveAlloc(a, &.{ cwd, ".zpi", "agent" });
}

fn resolvePath(a: std.mem.Allocator, cwd: []const u8, home: ?[]const u8, raw: []const u8) ![]u8 {
    if (!std.unicode.utf8ValidateSlice(raw) or std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidSkillPath;
    const expanded = if (std.mem.eql(u8, raw, "~"))
        try a.dupe(u8, home orelse return error.MissingHome)
    else if (std.mem.startsWith(u8, raw, "~/"))
        try std.fs.path.join(a, &.{ home orelse return error.MissingHome, raw[2..] })
    else
        try a.dupe(u8, raw);
    defer a.free(expanded);
    return std.fs.path.resolveAlloc(a, &.{ cwd, expanded });
}

fn scanDirectory(
    a: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    source_label: []const u8,
    promote_explicit: bool,
    depth: usize,
    remaining: *usize,
    visited: *std.StringHashMapUnmanaged(void),
    result: *std.ArrayList(Skill),
) !void {
    if (depth > max_depth or (!promote_explicit and result.items.len >= max_skills) or remaining.* == 0) return;

    const canon_z = std.Io.Dir.cwd().realPathFileAlloc(io, directory, a) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return,
    };
    defer a.free(canon_z);
    if (visited.contains(canon_z)) return;
    try visited.ensureUnusedCapacity(a, 1);
    visited.putAssumeCapacity(try a.dupe(u8, canon_z), {});

    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied => return,
        else => return err,
    };
    defer dir.close(io);
    var iterator = dir.iterate();
    while (remaining.* > 0) {
        const entry = (try iterator.next(io)) orelse break;
        remaining.* -= 1;
        if (!promote_explicit and result.items.len >= max_skills) break;
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, "node_modules")) continue;
        const child = try std.fs.path.join(a, &.{ directory, entry.name });
        defer a.free(child);
        const kind: std.Io.File.Kind = if (entry.kind == .sym_link)
            (std.Io.Dir.cwd().statFile(io, child, .{}) catch |err| switch (err) {
                error.Canceled => return err,
                else => continue,
            }).kind
        else
            entry.kind;
        if (kind == .file and std.mem.eql(u8, entry.name, "SKILL.md")) {
            try addFile(a, io, child, source_label, promote_explicit, result);
        } else if (kind == .directory) {
            try scanDirectory(a, io, child, source_label, promote_explicit, depth + 1, remaining, visited, result);
        }
    }
}

fn addFile(a: std.mem.Allocator, io: std.Io, path: []const u8, source_label: []const u8, promote_explicit: bool, result: *std.ArrayList(Skill)) !void {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_skill_bytes + 1)) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return,
    };
    defer a.free(bytes);
    if (bytes.len > max_skill_bytes or !std.unicode.utf8ValidateSlice(bytes)) return;
    var parsed = (parseSkillAlloc(a, path, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    }) orelse return;
    defer parsed.deinit(a);
    for (result.items) |*existing| {
        if (std.mem.eql(u8, existing.name, parsed.name)) {
            if (promote_explicit) existing.explicit = true;
            return;
        }
    }
    if (result.items.len >= max_skills) return error.TooManySkills;
    const owned_path = try a.dupe(u8, path);
    errdefer a.free(owned_path);
    const base = try a.dupe(u8, std.fs.path.dirname(path).?);
    errdefer a.free(base);
    const owned_source = try a.dupe(u8, source_label);
    errdefer a.free(owned_source);
    const owned_name = try a.dupe(u8, parsed.name);
    errdefer a.free(owned_name);
    const description = try a.dupe(u8, parsed.description);
    errdefer a.free(description);
    const arg_hint = if (parsed.argument_hint) |h| try a.dupe(u8, h) else null;
    errdefer if (arg_hint) |h| a.free(h);
    const lic = if (parsed.license) |l| try a.dupe(u8, l) else null;
    errdefer if (lic) |l| a.free(l);

    var allowed_tools: [][]const u8 = &.{};
    if (parsed.allowed_tools.len > 0) {
        allowed_tools = try a.alloc([]const u8, parsed.allowed_tools.len);
        var filled: usize = 0;
        errdefer {
            for (allowed_tools[0..filled]) |t| a.free(t);
            a.free(allowed_tools);
        }
        for (parsed.allowed_tools, 0..) |t, i| {
            allowed_tools[i] = try a.dupe(u8, t);
            filled += 1;
        }
    }
    errdefer {
        for (allowed_tools) |t| a.free(t);
        if (allowed_tools.len > 0) a.free(allowed_tools);
    }

    try result.append(a, .{
        .name = owned_name,
        .description = description,
        .path = owned_path,
        .base_dir = base,
        .source_label = owned_source,
        .explicit = promote_explicit,
        .disable_model_invocation = parsed.disabled,
        .user_invocable = parsed.user_invocable,
        .argument_hint = arg_hint,
        .allowed_tools = allowed_tools,
        .license = lic,
    });
}

const Parsed = struct {
    name: []u8,
    description: []u8,
    disabled: bool = false,
    user_invocable: bool = true,
    argument_hint: ?[]u8 = null,
    allowed_tools: [][]u8 = &.{},
    license: ?[]u8 = null,

    fn deinit(self: *Parsed, a: std.mem.Allocator) void {
        a.free(self.name);
        a.free(self.description);
        if (self.argument_hint) |h| a.free(h);
        for (self.allowed_tools) |t| a.free(t);
        if (self.allowed_tools.len > 0) a.free(self.allowed_tools);
        if (self.license) |l| a.free(l);
        self.* = undefined;
    }
};

const FrontmatterKey = enum {
    name,
    description,
    disable_model_invocation,
    user_invocable,
    argument_hint,
    allowed_tools,
    license,
    other,
};

const MultilineMode = enum { none, folded, literal, list_allowed_tools };

fn parseSkillAlloc(a: std.mem.Allocator, path: []const u8, bytes: []const u8) !?Parsed {
    const content = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    if (!std.mem.startsWith(u8, content, "---\n") and !std.mem.startsWith(u8, content, "---\r\n")) return null;
    const start: usize = if (std.mem.startsWith(u8, content, "---\r\n")) 5 else 4;
    const end = std.mem.indexOf(u8, content[start..], "\n---") orelse return null;
    if (start + end > max_frontmatter_bytes) return null;

    var name_slice: ?[]const u8 = null;
    var desc_buf: std.ArrayList(u8) = .empty;
    defer desc_buf.deinit(a);
    var has_description = false;
    var disabled = false;
    var user_invocable = true;
    var arg_hint_slice: ?[]const u8 = null;
    var license_slice: ?[]const u8 = null;
    var tools_list: std.ArrayList([]u8) = .empty;
    defer {
        for (tools_list.items) |t| a.free(t);
        tools_list.deinit(a);
    }

    var multi: MultilineMode = .none;
    var lines = std.mem.splitScalar(u8, content[start .. start + end], '\n');
    while (lines.next()) |line_raw_cr| {
        const line_raw = std.mem.trimEnd(u8, line_raw_cr, "\r");
        const is_indented = line_raw.len > 0 and (line_raw[0] == ' ' or line_raw[0] == '\t');
        const trimmed = std.mem.trim(u8, line_raw, " \t");

        if (multi != .none) {
            if (trimmed.len == 0) {
                if (multi == .literal and desc_buf.items.len > 0 and desc_buf.items.len < 1024) {
                    try desc_buf.append(a, '\n');
                }
                continue;
            }
            if (is_indented) {
                switch (multi) {
                    .folded => {
                        if (desc_buf.items.len > 0 and desc_buf.items.len < 1024) try desc_buf.append(a, ' ');
                        const rem = 1024 -| desc_buf.items.len;
                        if (rem > 0) try desc_buf.appendSlice(a, clipUtf8(trimmed, rem));
                        continue;
                    },
                    .literal => {
                        if (desc_buf.items.len > 0 and desc_buf.items.len < 1024) try desc_buf.append(a, '\n');
                        const rem = 1024 -| desc_buf.items.len;
                        if (rem > 0) try desc_buf.appendSlice(a, clipUtf8(trimmed, rem));
                        continue;
                    },
                    .list_allowed_tools => {
                        if (std.mem.startsWith(u8, trimmed, "- ")) {
                            const item = unquoteYaml(std.mem.trim(u8, trimmed[2..], " \t"));
                            try appendAllowedTool(a, &tools_list, item);
                        }
                        continue;
                    },
                    .none => {},
                }
            } else {
                multi = .none;
            }
        }

        // Ignore comments and nested indented keys (e.g. under `metadata:`).
        if (trimmed.len == 0 or trimmed[0] == '#' or is_indented) continue;

        const colon = std.mem.indexOfScalar(u8, line_raw, ':') orelse continue;
        const key_text = std.mem.trim(u8, line_raw[0..colon], " \t");
        const key: FrontmatterKey = if (std.mem.eql(u8, key_text, "name"))
            .name
        else if (std.mem.eql(u8, key_text, "description"))
            .description
        else if (std.mem.eql(u8, key_text, "disable-model-invocation"))
            .disable_model_invocation
        else if (std.mem.eql(u8, key_text, "user-invocable"))
            .user_invocable
        else if (std.mem.eql(u8, key_text, "argument-hint"))
            .argument_hint
        else if (std.mem.eql(u8, key_text, "allowed-tools"))
            .allowed_tools
        else if (std.mem.eql(u8, key_text, "license"))
            .license
        else
            .other;

        const raw_val = std.mem.trim(u8, line_raw[colon + 1 ..], " \t");
        switch (key) {
            .name => name_slice = unquoteYaml(raw_val),
            .description => {
                has_description = true;
                desc_buf.clearRetainingCapacity();
                if (raw_val.len == 0 or std.mem.eql(u8, raw_val, ">") or std.mem.eql(u8, raw_val, ">-") or std.mem.eql(u8, raw_val, ">+")) {
                    multi = .folded;
                } else if (std.mem.eql(u8, raw_val, "|") or std.mem.eql(u8, raw_val, "|-") or std.mem.eql(u8, raw_val, "|+")) {
                    multi = .literal;
                } else {
                    const clean = unquoteYaml(raw_val);
                    try desc_buf.appendSlice(a, clean);
                    multi = .folded;
                }
            },
            .disable_model_invocation => {
                const v = unquoteYaml(raw_val);
                if (std.mem.eql(u8, v, "true")) disabled = true else if (std.mem.eql(u8, v, "false")) disabled = false else return null;
            },
            .user_invocable => {
                const v = unquoteYaml(raw_val);
                if (std.mem.eql(u8, v, "true")) user_invocable = true else if (std.mem.eql(u8, v, "false")) user_invocable = false else return null;
            },
            .argument_hint => {
                const v = unquoteYaml(raw_val);
                if (v.len > 0 and v.len <= 128) arg_hint_slice = v;
            },
            .license => {
                const v = unquoteYaml(raw_val);
                if (v.len > 0 and v.len <= 128) license_slice = v;
            },
            .allowed_tools => {
                if (raw_val.len == 0) {
                    multi = .list_allowed_tools;
                } else {
                    const v = unquoteYaml(raw_val);
                    // Handle `[Read, Grep]` or `Read, Grep` or `Read Grep`.
                    const inner = if (v.len >= 2 and v[0] == '[' and v[v.len - 1] == ']') v[1 .. v.len - 1] else v;
                    var tok_it = std.mem.tokenizeAny(u8, inner, ", \t");
                    while (tok_it.next()) |tok| {
                        try appendAllowedTool(a, &tools_list, unquoteYaml(tok));
                    }
                }
            },
            .other => {},
        }
    }

    const fallback = std.fs.path.basename(std.fs.path.dirname(path) orelse return null);
    const final_name = name_slice orelse fallback;
    if (final_name.len == 0 or final_name.len > 64 or !validName(final_name)) return null;
    if (!has_description) return null;
    const final_desc = std.mem.trim(u8, desc_buf.items, " \t\r\n");
    if (final_desc.len == 0 or final_desc.len > 1024) return null;

    const owned_name = try a.dupe(u8, final_name);
    errdefer a.free(owned_name);
    const owned_desc = try a.dupe(u8, final_desc);
    errdefer a.free(owned_desc);
    const owned_hint = if (arg_hint_slice) |h| try a.dupe(u8, h) else null;
    errdefer if (owned_hint) |h| a.free(h);
    const owned_lic = if (license_slice) |l| try a.dupe(u8, l) else null;
    errdefer if (owned_lic) |l| a.free(l);
    const owned_tools = try tools_list.toOwnedSlice(a);

    return .{
        .name = owned_name,
        .description = owned_desc,
        .disabled = disabled,
        .user_invocable = user_invocable,
        .argument_hint = owned_hint,
        .allowed_tools = owned_tools,
        .license = owned_lic,
    };
}

fn unquoteYaml(raw: []const u8) []const u8 {
    if (raw.len >= 2 and ((raw[0] == '"' and raw[raw.len - 1] == '"') or (raw[0] == '\'' and raw[raw.len - 1] == '\''))) {
        return raw[1 .. raw.len - 1];
    }
    return raw;
}

fn clipUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var n = max_bytes;
    while (n > 0 and (text[n] & 0xc0) == 0x80) : (n -= 1) {}
    return text[0..n];
}

fn appendAllowedTool(a: std.mem.Allocator, list: *std.ArrayList([]u8), raw: []const u8) !void {
    if (raw.len == 0 or raw.len > 128 or list.items.len >= max_allowed_tools) return;
    for (list.items) |existing| if (std.mem.eql(u8, existing, raw)) return;
    const dup = try a.dupe(u8, raw);
    errdefer a.free(dup);
    try list.append(a, dup);
}

fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (name[0] == '-' or name[name.len - 1] == '-' or name[0] == '_' or name[name.len - 1] == '_') return false;
    if (std.mem.indexOf(u8, name, "--") != null) return false;
    for (name) |byte| {
        if (!((byte >= 'a' and byte <= 'z') or (byte >= '0' and byte <= '9') or byte == '-' or byte == '_')) return false;
    }
    return true;
}

fn escapeXml(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '"' => try out.appendSlice(a, "&quot;"),
        '\'' => try out.appendSlice(a, "&apos;"),
        else => try out.append(a, byte),
    };
}

test "skills frontmatter rejects malformed names and invocation flags" {
    const a = std.testing.allocator;
    try std.testing.expect((try parseSkillAlloc(a, "/skills/fallback/SKILL.md", "---\nname: Invalid_Name\ndescription: invalid\n---\n")) == null);
    try std.testing.expect((try parseSkillAlloc(a, "/skills/fallback/SKILL.md", "---\nname: valid-name\ndescription: valid\ndisable-model-invocation: yes\n---\n")) == null);
    try std.testing.expect((try parseSkillAlloc(a, "/skills/fallback/SKILL.md", "---\nname: valid-name\ndescription: valid\nuser-invocable: maybe\n---\n")) == null);
    var ok = (try parseSkillAlloc(a, "/skills/fallback/SKILL.md", "---\nname: valid_name\ndescription: valid\ndisable-model-invocation: false\n---\n")).?;
    defer ok.deinit(a);
    try std.testing.expectEqualStrings("valid_name", ok.name);
}

test "skills discover bounded frontmatter and format visible entries" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);
    try tmp.dir.createDirPath(std.testing.io, "skills/pdf-tools");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "skills/pdf-tools/SKILL.md", .data = "---\nname: pdf-tools\ndescription: Read PDF files & tables.\n---\nUse the read tool.\n" });
    try tmp.dir.createDirPath(std.testing.io, "home/.agents/skills/user-agent-skill");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/.agents/skills/user-agent-skill/SKILL.md", .data = "---\nname: user-agent-skill\ndescription: Automatically loaded user skill.\n---\n" });
    try tmp.dir.createDirPath(std.testing.io, "skills/hidden");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "skills/hidden/SKILL.md", .data = "---\nname: hidden\ndescription: hidden\ndisable-model-invocation: true\n---\n" });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const found = try discover(a, std.testing.io, root, root, home, null, &.{"skills"}, false, true);
    defer freeSkills(a, found);
    try std.testing.expectEqual(@as(usize, 3), found.len);
    try std.testing.expectEqualStrings("user-agent-skill", found[0].name);
    const prompt = try formatPrompt(a, found);
    defer a.free(prompt);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "pdf-tools") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "hidden") == null);
    const expanded = try expandCommand(a, std.testing.io, "/skill:pdf-tools extract report.pdf", found);
    defer a.free(expanded.?);
    try std.testing.expect(std.mem.indexOf(u8, expanded.?, "Use the read tool.") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded.?, "---") == null);
    try std.testing.expect(std.mem.endsWith(u8, expanded.?, "extract report.pdf"));
    const newline_expanded = try expandCommand(a, std.testing.io, "/skill:pdf-tools\nextract report.pdf", found);
    defer a.free(newline_expanded.?);
    try std.testing.expect(std.mem.indexOf(u8, newline_expanded.?, "Use the read tool.") != null);
    try std.testing.expect(std.mem.endsWith(u8, newline_expanded.?, "extract report.pdf"));
    try std.testing.expect((try expandCommand(a, std.testing.io, "/skill:unknown", found)) == null);

    const command = "/skill:pdf-tools extract report.pdf";
    // A failed late load leaves the original command available to the model.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "skills/pdf-tools/SKILL.md", .data = "malformed" });
    try std.testing.expect((try expandCommand(a, std.testing.io, command, found)) == null);
    try tmp.dir.deleteFile(std.testing.io, "skills/pdf-tools/SKILL.md");
    try std.testing.expect((try expandCommand(a, std.testing.io, command, found)) == null);
}

test "skills discover user resources but not project resources by default" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);
    try tmp.dir.createDirPath(std.testing.io, "agent/skills/user-skill");
    try tmp.dir.createDirPath(std.testing.io, "project/.agents/skills/project-skill");
    const user_file = try std.fs.path.join(a, &.{ root, "agent/skills/user-skill/SKILL.md" });
    defer a.free(user_file);
    const project_file = try std.fs.path.join(a, &.{ root, "project/.agents/skills/project-skill/SKILL.md" });
    defer a.free(project_file);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "agent/skills/user-skill/SKILL.md", .data = "---\nname: user-skill\ndescription: User instructions.\n---\nUser body." });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "project/.agents/skills/project-skill/SKILL.md", .data = "---\nname: project-skill\ndescription: Project instructions.\n---\nProject body." });
    const project_dir = try std.fs.path.join(a, &.{ root, "project" });
    defer a.free(project_dir);
    const found = try discover(a, std.testing.io, root, project_dir, root, "agent", &.{}, false, true);
    defer freeSkills(a, found);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("user-skill", found[0].name);
    const disabled = try discover(a, std.testing.io, root, project_dir, root, "agent", &.{project_file}, false, false);
    defer freeSkills(a, disabled);
    try std.testing.expectEqual(@as(usize, 0), disabled.len);
    const trusted = try discover(a, std.testing.io, root, project_dir, root, "agent", &.{}, true, true);
    defer freeSkills(a, trusted);
    try std.testing.expectEqual(@as(usize, 2), trusted.len);
    try std.testing.expectEqualStrings("user-skill", trusted[0].name);
    try std.testing.expectEqualStrings("project-skill", trusted[1].name);
}

test "skills ecosystem: claude/codex/opencode roots, multiline YAML, metadata isolation, variables, and bundled resources" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);

    try tmp.dir.createDirPath(io, "home/.claude/skills/deploy_helper/references");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.claude/skills/deploy_helper/references/guide.md", .data = "# Guide\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.claude/skills/deploy_helper/SKILL.md",
        .data =
        \\---
        \\name: deploy_helper
        \\description: >
        \\  Deploy applications safely
        \\  with preflight checks.
        \\argument-hint: <env> [region]
        \\allowed-tools:
        \\  - Read
        \\  - Bash(git:*)
        \\metadata:
        \\  name: must-not-shadow
        \\  description: must-not-shadow
        \\---
        \\Dir=${CLAUDE_SKILL_DIR} Target=$1 Args=$ARGUMENTS
        ,
    });

    try tmp.dir.createDirPath(io, "home/.codex/skills/model-only");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.codex/skills/model-only/SKILL.md",
        .data = "---\nname: model-only\ndescription: Internal helper.\nuser-invocable: false\n---\nBody\n",
    });

    try tmp.dir.createDirPath(io, "project/.opencode/skills/proj-oc");
    try tmp.dir.writeFile(io, .{
        .sub_path = "project/.opencode/skills/proj-oc/SKILL.md",
        .data = "---\nname: proj-oc\ndescription: OpenCode project skill.\n---\nBody\n",
    });

    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const project_dir = try std.fs.path.join(a, &.{ root, "project" });
    defer a.free(project_dir);

    // Untrusted project skills are counted without loading.
    try std.testing.expectEqual(@as(usize, 1), try detectUntrustedProjectSkills(a, io, project_dir));

    const found = try discoverWithOptions(a, io, .{
        .launch_cwd = root,
        .cwd = project_dir,
        .home = home,
        .agent_dir_env = null,
        .trust_project = false,
        .enabled = true,
    });
    defer freeSkills(a, found);
    try std.testing.expectEqual(@as(usize, 2), found.len);
    try std.testing.expectEqualStrings("deploy_helper", found[0].name);
    try std.testing.expectEqualStrings("Deploy applications safely with preflight checks.", found[0].description);
    try std.testing.expectEqualStrings("<env> [region]", found[0].argument_hint.?);
    try std.testing.expectEqual(@as(usize, 2), found[0].allowed_tools.len);
    try std.testing.expectEqualStrings("user:.claude", found[0].source_label);

    // model-only skill cannot be expanded by /skill:.
    try std.testing.expect((try expandCommand(a, io, "/skill:model-only hi", found)) == null);

    // Variable expansion and bundled file listing work on load.
    const expanded = (try expandCommand(a, io, "/skill:deploy_helper prod us-east-1", found)).?;
    defer a.free(expanded);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "allowed-tools=\"Read, Bash(git:*)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "Bundled files: references/guide.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, "Target=prod Args=prod us-east-1") != null);
    try std.testing.expect(std.mem.indexOf(u8, expanded, found[0].base_dir) != null);
    // Arguments already expanded in-body should not be duplicated after </skill>.
    try std.testing.expect(std.mem.endsWith(u8, expanded, "</skill>"));

    // Trusted project discovers `.opencode/skills`.
    const trusted = try discoverWithOptions(a, io, .{
        .launch_cwd = root,
        .cwd = project_dir,
        .home = home,
        .agent_dir_env = null,
        .trust_project = true,
        .enabled = true,
    });
    defer freeSkills(a, trusted);
    try std.testing.expectEqual(@as(usize, 3), trusted.len);
    try std.testing.expectEqualStrings("proj-oc", trusted[2].name);
    try std.testing.expectEqualStrings("project:.opencode", trusted[2].source_label);
}

test "skills discovery follows symlinked skill directories and breaks symlink cycles safely" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    const root = try std.fs.path.resolveAlloc(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(root);

    try tmp.dir.createDirPath(io, "external/linked-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = "external/linked-skill/SKILL.md",
        .data = "---\nname: linked-skill\ndescription: Discovered through symlink.\n---\nBody.\n",
    });
    try tmp.dir.createDirPath(io, "home/.agents/skills");

    const target_dir = try std.fs.path.join(a, &.{ root, "external", "linked-skill" });
    defer a.free(target_dir);
    const home_skills = try std.fs.path.join(a, &.{ root, "home", ".agents", "skills" });
    defer a.free(home_skills);
    const link_path = try std.fs.path.join(a, &.{ home_skills, "linked-skill" });
    defer a.free(link_path);
    const cycle_link = try std.fs.path.join(a, &.{ target_dir, "loop-back" });
    defer a.free(cycle_link);

    try std.Io.Dir.cwd().symLink(io, target_dir, link_path, .{ .is_directory = true });
    try std.Io.Dir.cwd().symLink(io, home_skills, cycle_link, .{ .is_directory = true });

    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);
    const found = try discoverWithOptions(a, io, .{
        .launch_cwd = root,
        .cwd = root,
        .home = home,
        .agent_dir_env = null,
        .trust_project = false,
        .enabled = true,
    });
    defer freeSkills(a, found);
    try std.testing.expectEqual(@as(usize, 1), found.len);
    try std.testing.expectEqualStrings("linked-skill", found[0].name);
    try std.testing.expectEqualStrings("user:.agents", found[0].source_label);
}

test "skills expansion caps output size, preserves Windows quoted paths, clips multiline UTF-8 safely, and handles OOM" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    // 1. Windows quoted path preservation + UNC path + escaped quotes in splitShellTokensAlloc.
    const toks = try splitShellTokensAlloc(a, "\"C:\\work\\project\" \"\\\\server\\share\\file\" \"two words\" \"say \\\"hi\\\"\"");
    defer {
        for (toks) |t| a.free(t);
        a.free(toks);
    }
    try std.testing.expectEqual(@as(usize, 4), toks.len);
    try std.testing.expectEqualStrings("C:\\work\\project", toks[0]);
    try std.testing.expectEqualStrings("\\\\server\\share\\file", toks[1]);
    try std.testing.expectEqualStrings("two words", toks[2]);
    try std.testing.expectEqualStrings("say \"hi\"", toks[3]);

    // 2. Repeated $ARGUMENTS hits SkillExpansionTooLarge budget.
    const big_arg = try a.alloc(u8, 40 * 1024);
    defer a.free(big_arg);
    @memset(big_arg, 'A');
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(a);
    for (0..20) |_| try body_buf.appendSlice(a, "$ARGUMENTS\n");
    var used = false;
    try std.testing.expectError(error.SkillExpansionTooLarge, renderSkillBodyAlloc(a, body_buf.items, "/base", big_arg, &used));

    // 3. Multiline CJK description crossing 1024-byte boundary stays valid UTF-8.
    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(a);
    try md.appendSlice(a, "---\nname: cjk-skill\ndescription: >\n  ");
    for (0..400) |_| try md.appendSlice(a, "中文");
    try md.appendSlice(a, "\n---\nBody\n");
    var parsed = (try parseSkillAlloc(a, "/skills/cjk-skill/SKILL.md", md.items)).?;
    defer parsed.deinit(a);
    try std.testing.expect(parsed.description.len <= 1024);
    try std.testing.expect(std.unicode.utf8ValidateSlice(parsed.description));

    // 4. OOM loops over listBundledResourcesAlloc (nested dir, proving no double-free), splitShellTokensAlloc, and parseSkillAlloc.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.createDirPath(io, "references/nested");
    try tmp.dir.writeFile(io, .{ .sub_path = "references/nested/guide.md", .data = "hi" });

    var fail_idx: usize = 0;
    while (fail_idx < 24) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = listBundledResourcesAlloc(fa.allocator(), io, root);
        if (res) |items| {
            for (items) |it| fa.allocator().free(it);
            fa.allocator().free(items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    fail_idx = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = splitShellTokensAlloc(fa.allocator(), "\"C:\\a\\b\" arg2 arg3");
        if (res) |items| {
            for (items) |it| fa.allocator().free(it);
            fa.allocator().free(items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    fail_idx = 0;
    while (fail_idx < 24) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = parseSkillAlloc(fa.allocator(), "/skills/demo/SKILL.md", "---\nname: demo\ndescription: >\n  line one\n  line two\nallowed-tools:\n  - read\n  - grep\n---\nbody\n");
        if (res) |maybe_p| {
            if (maybe_p) |p_val| {
                var p = p_val;
                p.deinit(fa.allocator());
            }
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // 5. OOM loops over full recursive directory walkers (discoverWithOptions & detectUntrustedProjectSkills)
    // proving zero double-free on visited-directory keys when recursion fails mid-walk.
    try tmp.dir.createDirPath(io, "proj/.agents/skills/nested/sub-skill");
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/.agents/skills/nested/sub-skill/SKILL.md",
        .data = "---\nname: sub-skill\ndescription: Nested skill.\n---\nBody\n",
    });
    const proj_dir = try std.fs.path.join(a, &.{ root, "proj" });
    defer a.free(proj_dir);

    fail_idx = 0;
    while (fail_idx < 40) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = detectUntrustedProjectSkills(fa.allocator(), io, proj_dir);
        if (res) |n| {
            try std.testing.expectEqual(@as(usize, 1), n);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    fail_idx = 0;
    while (fail_idx < 48) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = discoverWithOptions(fa.allocator(), io, .{
            .launch_cwd = proj_dir,
            .cwd = proj_dir,
            .home = null,
            .agent_dir_env = null,
            .trust_project = true,
            .enabled = true,
        });
        if (res) |found| {
            defer freeSkills(fa.allocator(), found);
            try std.testing.expectEqual(@as(usize, 1), found.len);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // R4-10: Bundled-resource discovery bounds total examined directory entries (even dotfiles).
    const refs_dir = try std.fs.path.join(a, &.{ proj_dir, ".agents", "skills", "demo", "references" });
    defer a.free(refs_dir);
    try std.Io.Dir.cwd().createDirPath(io, refs_dir);
    for (0..300) |i| {
        const dot_name = try a.print(".hidden_{d}", .{i});
        defer a.free(dot_name);
        const dot_path = try std.fs.path.join(a, &.{ refs_dir, dot_name });
        defer a.free(dot_path);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dot_path, .data = "x" });
    }
    const skill_base = try std.fs.path.join(a, &.{ proj_dir, ".agents", "skills", "demo" });
    defer a.free(skill_base);
    const bundled = try listBundledResourcesAlloc(a, io, skill_base);
    defer {
        for (bundled) |b| a.free(b);
        a.free(bundled);
    }
    try std.testing.expect(bundled.len <= max_bundled_resources);
}

test "skills tiered disclosure, discoverExternal gate, UTF-8 description truncation, and search ranking" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);

    try tmp.dir.createDirPath(io, "home/.agents/skills/core-agents");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.agents/skills/core-agents/SKILL.md",
        .data = "---\nname: core-agents\ndescription: Core agents skill.\n---\nBody\n",
    });
    try tmp.dir.createDirPath(io, "home/.claude/skills/ext-claude");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.claude/skills/ext-claude/SKILL.md",
        .data = "---\nname: ext-claude\ndescription: External Claude skill.\n---\nBody\n",
    });

    const home = try std.fs.path.join(a, &.{ root, "home" });
    defer a.free(home);

    // discover_external = false skips ~/.claude, ~/.codex, ~/.opencode.
    const no_ext = try discoverWithOptions(a, io, .{
        .launch_cwd = root,
        .cwd = root,
        .home = home,
        .agent_dir_env = null,
        .discover_external = false,
    });
    defer freeSkills(a, no_ext);
    try std.testing.expectEqual(@as(usize, 1), no_ext.len);
    try std.testing.expectEqualStrings("core-agents", no_ext[0].name);

    // Build synthetic skills covering user, project, explicit, pinned, disabled, and CJK.
    const long_cjk = "中文描述信息用于测试UTF8截断边界确保不会截断半个多字节字符并且正确添加省略号提示";
    const sample = [_]Skill{
        .{
            .name = "pinned-user",
            .description = long_cjk,
            .path = "/u/pinned-user/SKILL.md",
            .base_dir = "/u/pinned-user",
            .source_label = "user:.zpi",
        },
        .{
            .name = "proj-rule",
            .description = "Project workflow guidelines for Cloudflare Workers deployment.",
            .path = "/p/.agents/skills/proj-rule/SKILL.md",
            .base_dir = "/p/.agents/skills/proj-rule",
            .source_label = "project:.agents",
        },
        .{
            .name = "explicit-tool",
            .description = "Explicitly loaded helper.",
            .path = "/e/explicit-tool/SKILL.md",
            .base_dir = "/e/explicit-tool",
            .source_label = "explicit",
        },
        .{
            .name = "cold-pdf",
            .description = "Extract tables and text from PDF documents.",
            .path = "/u/cold-pdf/SKILL.md",
            .base_dir = "/u/cold-pdf",
            .source_label = "user:.claude",
            .argument_hint = "<file.pdf>",
        },
        .{
            .name = "cold-zig",
            .description = "Zig 0.17 编译器升级与迁移指南。",
            .path = "/u/cold-zig/SKILL.md",
            .base_dir = "/u/cold-zig",
            .source_label = "user:.agents",
        },
        .{
            .name = "muted-skill",
            .description = "Should be hidden by settings.skills.disabled.",
            .path = "/u/muted-skill/SKILL.md",
            .base_dir = "/u/muted-skill",
            .source_label = "user:.codex",
        },
    };
    const pinned = [_][]const u8{"pinned-user"};
    const disabled = [_][]const u8{"muted-skill"};

    // 1. auto mode with threshold >= visible (5 <= 16) => full mode.
    const full_res = try formatPromptWithOptions(a, &sample, .{
        .mode = .auto,
        .tiered_threshold = 16,
        .max_description_bytes = 40,
        .pinned = &pinned,
        .disabled = &disabled,
        .has_search_tool = false,
    });
    defer a.free(full_res.text);
    try std.testing.expectEqual(EffectivePromptMode.full, full_res.summary.effective_mode);
    try std.testing.expectEqual(@as(usize, 5), full_res.summary.total_visible);
    try std.testing.expect(std.unicode.utf8ValidateSlice(full_res.text));
    try std.testing.expect(std.mem.indexOf(u8, full_res.text, "muted-skill") == null);
    try std.testing.expect(std.mem.indexOf(u8, full_res.text, "<other_skills") == null);
    try std.testing.expect(std.mem.indexOf(u8, full_res.text, "...") != null);

    // 2. auto mode with threshold < visible (5 > 3) => tiered mode.
    const tiered_res = try formatPromptWithOptions(a, &sample, .{
        .mode = .auto,
        .tiered_threshold = 3,
        .max_description_bytes = 40,
        .pinned = &pinned,
        .disabled = &disabled,
        .has_search_tool = true,
    });
    defer a.free(tiered_res.text);
    try std.testing.expectEqual(EffectivePromptMode.tiered, tiered_res.summary.effective_mode);
    try std.testing.expectEqual(@as(usize, 5), tiered_res.summary.total_visible);
    try std.testing.expectEqual(@as(usize, 3), tiered_res.summary.hot_count);
    try std.testing.expectEqual(@as(usize, 2), tiered_res.summary.cold_count);
    try std.testing.expect(std.unicode.utf8ValidateSlice(tiered_res.text));
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "call `skill_search`") != null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "<available_skills mode=\"tiered\" total=\"5\" hot=\"3\" cold=\"2\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "<name>pinned-user</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "<name>proj-rule</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "<name>explicit-tool</name>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "<other_skills count=\"2\">cold-pdf, cold-zig</other_skills>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "/u/cold-pdf/SKILL.md") == null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_res.text, "muted-skill") == null);

    // 3. tiered mode without search tool omits skill_search instruction.
    const tiered_no_tool = try formatPromptWithOptions(a, &sample, .{
        .mode = .tiered,
        .pinned = &pinned,
        .disabled = &disabled,
        .has_search_tool = false,
    });
    defer a.free(tiered_no_tool.text);
    try std.testing.expect(std.mem.indexOf(u8, tiered_no_tool.text, "skill_search") == null);
    try std.testing.expect(std.mem.indexOf(u8, tiered_no_tool.text, "/skill:<name>") != null);

    // 4. off mode produces empty prompt.
    const off_res = try formatPromptWithOptions(a, &sample, .{ .mode = .off, .disabled = &disabled });
    defer a.free(off_res.text);
    try std.testing.expectEqual(EffectivePromptMode.off, off_res.summary.effective_mode);
    try std.testing.expectEqualStrings("", off_res.text);

    // 5. searchSkillsAlloc: exact name, case-insensitive, CJK, disabled exclusion, empty query.
    const pdf_hits = try searchSkillsAlloc(a, &sample, &disabled, "PDF tables", 8);
    defer a.free(pdf_hits);
    try std.testing.expectEqual(@as(usize, 1), pdf_hits.len);
    try std.testing.expectEqual(@as(usize, 3), pdf_hits[0].index);

    const exact_hits = try searchSkillsAlloc(a, &sample, &disabled, "COLD-PDF", 8);
    defer a.free(exact_hits);
    try std.testing.expectEqual(@as(usize, 1), exact_hits.len);
    try std.testing.expect(exact_hits[0].score >= 100);

    const cjk_hits = try searchSkillsAlloc(a, &sample, &disabled, "迁移指南", 8);
    defer a.free(cjk_hits);
    try std.testing.expectEqual(@as(usize, 1), cjk_hits.len);
    try std.testing.expectEqual(@as(usize, 4), cjk_hits[0].index);

    const muted_hits = try searchSkillsAlloc(a, &sample, &disabled, "muted-skill", 8);
    defer a.free(muted_hits);
    try std.testing.expectEqual(@as(usize, 0), muted_hits.len);

    const list_hits = try searchSkillsAlloc(a, &sample, &disabled, "  ", 2);
    defer a.free(list_hits);
    try std.testing.expectEqual(@as(usize, 2), list_hits.len);
    try std.testing.expectEqual(@as(usize, 0), list_hits[0].index);
    try std.testing.expectEqual(@as(usize, 1), list_hits[1].index);

    // 6. Explicit promotion of already-discovered installed skills (both dir and SKILL.md path).
    try tmp.dir.createDirPath(io, "home/.zpi/agent/skills/installed-alpha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.zpi/agent/skills/installed-alpha/SKILL.md",
        .data = "---\nname: installed-alpha\ndescription: Already installed user skill.\n---\nBody\n",
    });
    const alpha_dir = try std.fs.path.join(a, &.{ home, ".zpi", "agent", "skills", "installed-alpha" });
    defer a.free(alpha_dir);
    const alpha_file = try std.fs.path.join(a, &.{ alpha_dir, "SKILL.md" });
    defer a.free(alpha_file);

    for ([_][]const u8{ alpha_dir, alpha_file }) |explicit_target| {
        const promoted = try discoverWithOptions(a, io, .{
            .launch_cwd = root,
            .cwd = root,
            .home = home,
            .agent_dir_env = null,
            .explicit_paths = &.{explicit_target},
            .discover_external = false,
        });
        defer freeSkills(a, promoted);
        try std.testing.expectEqual(@as(usize, 2), promoted.len);
        const prom_res = try formatPromptWithOptions(a, promoted, .{
            .mode = .tiered,
            .has_search_tool = true,
        });
        defer a.free(prom_res.text);
        try std.testing.expectEqual(@as(usize, 1), prom_res.summary.hot_count);
        try std.testing.expectEqual(@as(usize, 1), prom_res.summary.cold_count);
        try std.testing.expect(prom_res.summary.has_search_tool);
        try std.testing.expect(std.mem.indexOf(u8, prom_res.text, "<name>installed-alpha</name>") != null);
    }

    // 7. XML-escaped description byte cap: 32 '&' chars must not exceed 32 bytes inside <description>.
    const amp_skill = [_]Skill{.{
        .name = "amp-test",
        .description = "&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&&",
        .path = "/u/amp-test/SKILL.md",
        .base_dir = "/u/amp-test",
        .source_label = "user:.zpi",
    }};
    const amp_res = try formatPromptWithOptions(a, &amp_skill, .{
        .mode = .full,
        .max_description_bytes = 32,
        .has_search_tool = true,
    });
    defer a.free(amp_res.text);
    try std.testing.expect(!amp_res.summary.has_search_tool);
    const open_tag = "<description>";
    const close_tag = "</description>";
    const d_start = std.mem.indexOf(u8, amp_res.text, open_tag).? + open_tag.len;
    const d_end = std.mem.indexOf(u8, amp_res.text, close_tag).?;
    const emitted_desc = amp_res.text[d_start..d_end];
    try std.testing.expect(emitted_desc.len <= 32);
    try std.testing.expect(std.mem.endsWith(u8, emitted_desc, "..."));
    try std.testing.expectEqualStrings("&amp;&amp;&amp;&amp;&amp;...", emitted_desc);
}
