//! Freestanding, zero-dependency structural outline and symbol/section extractor
//! for Context Mode 2.0.
//!
//! Runs identically in native binaries and `wasm32-freestanding` with zero host
//! imports. Single linear O(n) pass over `line_offsets`, bounded to
//! `max_sections` entries per indexed tool output.
const std = @import("std");

pub const max_sections: usize = 512;
const max_name_bytes: usize = 120;

pub const ContentKind = enum {
    zig,
    rust,
    go,
    python,
    js_ts,
    c_like,
    markdown,
    diff,
    json,
    log,
    plain,

    pub fn label(self: ContentKind) []const u8 {
        return switch (self) {
            .zig => "zig",
            .rust => "rust",
            .go => "go",
            .python => "python",
            .js_ts => "js/ts",
            .c_like => "c/c++",
            .markdown => "markdown",
            .diff => "diff",
            .json => "json",
            .log => "log",
            .plain => "plain",
        };
    }

    pub fn parse(value: []const u8) ?ContentKind {
        if (std.mem.eql(u8, value, "zig")) return .zig;
        if (std.mem.eql(u8, value, "rust")) return .rust;
        if (std.mem.eql(u8, value, "go")) return .go;
        if (std.mem.eql(u8, value, "python")) return .python;
        if (std.mem.eql(u8, value, "js/ts") or std.mem.eql(u8, value, "js_ts")) return .js_ts;
        if (std.mem.eql(u8, value, "c/c++") or std.mem.eql(u8, value, "c_like")) return .c_like;
        if (std.mem.eql(u8, value, "markdown")) return .markdown;
        if (std.mem.eql(u8, value, "diff")) return .diff;
        if (std.mem.eql(u8, value, "json")) return .json;
        if (std.mem.eql(u8, value, "log")) return .log;
        if (std.mem.eql(u8, value, "plain")) return .plain;
        return null;
    }
};

pub const SectionKind = enum {
    function,
    type_decl,
    test_block,
    heading,
    diff_file,
    diff_hunk,
    json_key,
    diagnostic,
    block,

    pub fn label(self: SectionKind) []const u8 {
        return switch (self) {
            .function => "fn",
            .type_decl => "type",
            .test_block => "test",
            .heading => "heading",
            .diff_file => "diff",
            .diff_hunk => "hunk",
            .json_key => "key",
            .diagnostic => "diag",
            .block => "block",
        };
    }

    pub fn parseSchemaFilter(value: []const u8) ?SectionKind {
        if (std.mem.eql(u8, value, "function")) return .function;
        if (std.mem.eql(u8, value, "type")) return .type_decl;
        if (std.mem.eql(u8, value, "test")) return .test_block;
        if (std.mem.eql(u8, value, "heading")) return .heading;
        if (std.mem.eql(u8, value, "diff")) return .diff_file;
        if (std.mem.eql(u8, value, "json")) return .json_key;
        if (std.mem.eql(u8, value, "diagnostic")) return .diagnostic;
        return null;
    }

    pub fn parseFilter(value: []const u8) ?SectionKind {
        if (std.mem.eql(u8, value, "any")) return null;
        if (std.mem.eql(u8, value, "function") or std.mem.eql(u8, value, "fn")) return .function;
        if (std.mem.eql(u8, value, "type") or std.mem.eql(u8, value, "type_decl")) return .type_decl;
        if (std.mem.eql(u8, value, "test") or std.mem.eql(u8, value, "test_block")) return .test_block;
        if (std.mem.eql(u8, value, "heading")) return .heading;
        if (std.mem.eql(u8, value, "diff") or std.mem.eql(u8, value, "diff_file")) return .diff_file;
        if (std.mem.eql(u8, value, "hunk") or std.mem.eql(u8, value, "diff_hunk")) return .diff_hunk;
        if (std.mem.eql(u8, value, "json") or std.mem.eql(u8, value, "json_key")) return .json_key;
        if (std.mem.eql(u8, value, "diagnostic") or std.mem.eql(u8, value, "diag")) return .diagnostic;
        return null;
    }

    pub fn matchesFilter(self: SectionKind, filter: SectionKind) bool {
        if (filter == .diff_file) return self == .diff_file or self == .diff_hunk;
        return self == filter;
    }
};

pub const Section = struct {
    kind: SectionKind,
    name: []u8,
    /// 0-indexed inclusive start line.
    start_line: usize,
    /// 0-indexed exclusive end line.
    end_line: usize,
    /// Optional exact byte slice within `content` (e.g. JSON key/value ranges
    /// where multiple sections can share a single minified source line).
    byte_start: ?usize = null,
    byte_end: ?usize = null,

    pub fn deinit(self: *Section, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.* = undefined;
    }
};

pub fn freeAll(allocator: std.mem.Allocator, sections: []Section) void {
    for (sections) |*sec| sec.deinit(allocator);
    allocator.free(sections);
}

pub fn detectKind(tool_name: []const u8, hint: []const u8, content: []const u8) ContentKind {
    _ = tool_name;
    const trimmed_hint = std.mem.trim(u8, hint, " \t\r\n");
    if (trimmed_hint.len > 0) {
        if (containsIgnoreCaseAscii(trimmed_hint, "git diff") or containsIgnoreCaseAscii(trimmed_hint, "git show")) {
            return .diff;
        }
        if (detectFromPathHint(trimmed_hint)) |k| return k;
    }

    const sample_len = @min(content.len, 2048);
    const sample = content[0..sample_len];
    if (std.mem.indexOf(u8, sample, "diff --git ") != null or
        (std.mem.indexOf(u8, sample, "\n--- a/") != null and std.mem.indexOf(u8, sample, "\n+++ b/") != null) or
        (std.mem.startsWith(u8, sample, "--- a/") and std.mem.indexOf(u8, sample, "\n+++ b/") != null))
    {
        return .diff;
    }
    if (std.mem.indexOf(u8, sample, "const std = @import(") != null or std.mem.indexOf(u8, sample, "\npub fn ") != null) {
        return .zig;
    }
    const trimmed_sample = std.mem.trimStart(u8, sample, " \t\r\n");
    if (trimmed_sample.len > 1 and trimmed_sample[0] == '{' and std.mem.indexOf(u8, trimmed_sample, "\":") != null) {
        return .json;
    }

    var heading_lines: usize = 0;
    var diag_lines: usize = 0;
    var it = std.mem.splitScalar(u8, sample, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \t\r");
        if (line.len == 0) continue;
        if (parseMarkdownHeading(line) != null) heading_lines += 1;
        if (isDiagnosticHeader(line)) diag_lines += 1;
    }
    if (diag_lines >= 2) return .log;
    if (heading_lines >= 2) return .markdown;
    if (diag_lines >= 1) return .log;
    return .plain;
}

fn detectFromPathHint(hint: []const u8) ?ContentKind {
    // Strip URL query/fragment first, keeping spaces intact for paths like `C:\My Folder\src.py`.
    var end = hint.len;
    if (std.mem.indexOfAny(u8, hint, "?#")) |q| end = @min(end, q);
    const trimmed = std.mem.trim(u8, hint[0..end], " \t\r\n");
    if (trimmed.len == 0) return null;
    if (detectExtensionInToken(trimmed)) |k| return k;
    // Fall back to whitespace-separated tokens (e.g. `cat src/foo.rs` or `src/foo.zig (lines 1-50)`).
    var it = std.mem.tokenizeAny(u8, trimmed, " \t");
    while (it.next()) |tok| {
        const clean = std.mem.trim(u8, tok, "\"'(),[]");
        if (detectExtensionInToken(clean)) |k| return k;
    }
    return null;
}

fn detectExtensionInToken(raw_token: []const u8) ?ContentKind {
    var token = raw_token;
    // Strip one or two trailing `:digits` suffixes (line / column), preserving Windows drive letters (`C:`).
    var stripped: usize = 0;
    while (stripped < 2) : (stripped += 1) {
        const colon = std.mem.lastIndexOfScalar(u8, token, ':') orelse break;
        if (colon <= 1 or colon + 1 >= token.len) break;
        const suffix = token[colon + 1 ..];
        var all_digits = true;
        for (suffix) |ch| {
            if (!std.ascii.isDigit(ch)) {
                all_digits = false;
                break;
            }
        }
        if (!all_digits) break;
        token = token[0..colon];
    }
    const dot = std.mem.lastIndexOfScalar(u8, token, '.') orelse return null;
    const ext = token[dot..];
    if (eqlIgnoreCaseAscii(ext, ".zig") or eqlIgnoreCaseAscii(ext, ".zon")) return .zig;
    if (eqlIgnoreCaseAscii(ext, ".rs")) return .rust;
    if (eqlIgnoreCaseAscii(ext, ".go")) return .go;
    if (eqlIgnoreCaseAscii(ext, ".py") or eqlIgnoreCaseAscii(ext, ".pyi")) return .python;
    if (eqlIgnoreCaseAscii(ext, ".ts") or eqlIgnoreCaseAscii(ext, ".tsx") or
        eqlIgnoreCaseAscii(ext, ".js") or eqlIgnoreCaseAscii(ext, ".jsx") or
        eqlIgnoreCaseAscii(ext, ".mjs") or eqlIgnoreCaseAscii(ext, ".cjs"))
    {
        return .js_ts;
    }
    if (eqlIgnoreCaseAscii(ext, ".c") or eqlIgnoreCaseAscii(ext, ".h") or
        eqlIgnoreCaseAscii(ext, ".cc") or eqlIgnoreCaseAscii(ext, ".cpp") or
        eqlIgnoreCaseAscii(ext, ".hpp") or eqlIgnoreCaseAscii(ext, ".java") or
        eqlIgnoreCaseAscii(ext, ".cs"))
    {
        return .c_like;
    }
    if (eqlIgnoreCaseAscii(ext, ".md") or eqlIgnoreCaseAscii(ext, ".markdown") or eqlIgnoreCaseAscii(ext, ".mdx")) return .markdown;
    if (eqlIgnoreCaseAscii(ext, ".diff") or eqlIgnoreCaseAscii(ext, ".patch")) return .diff;
    if (eqlIgnoreCaseAscii(ext, ".json")) return .json;
    if (eqlIgnoreCaseAscii(ext, ".log")) return .log;
    return null;
}

/// Extract structural sections (functions, types, tests, headings, diff hunks,
/// top-level JSON keys, or diagnostic blocks) from `content` using `line_offsets`.
pub fn extractAlloc(
    allocator: std.mem.Allocator,
    kind: ContentKind,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    if (line_offsets.len == 0) return allocator.alloc(Section, 0);
    return switch (kind) {
        .zig, .rust, .go, .js_ts, .c_like => extractBraceLangAlloc(allocator, kind, content, line_offsets),
        .python => extractPythonAlloc(allocator, content, line_offsets),
        .markdown => extractMarkdownAlloc(allocator, content, line_offsets),
        .diff => extractDiffAlloc(allocator, content, line_offsets),
        .json => extractJsonAlloc(allocator, content, line_offsets),
        .log, .plain => extractDiagnosticsAlloc(allocator, content, line_offsets),
    };
}

fn lineAt(content: []const u8, line_offsets: []const usize, idx: usize) []const u8 {
    if (idx >= line_offsets.len) return "";
    const start = line_offsets[idx];
    var end = if (idx + 1 < line_offsets.len) line_offsets[idx + 1] else content.len;
    if (end > start and content[end - 1] == '\n') end -= 1;
    if (end > start and content[end - 1] == '\r') end -= 1;
    return content[start..end];
}

const OpenScope = struct {
    section_idx: usize,
    close_depth: i32,
    is_type: bool,
    type_name: []const u8,
};

fn extractBraceLangAlloc(
    allocator: std.mem.Allocator,
    kind: ContentKind,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer {
        for (sections.items) |*s| s.deinit(allocator);
        sections.deinit(allocator);
    }

    var open_scopes: [64]OpenScope = undefined;
    var open_len: usize = 0;
    var brace_depth: i32 = 0;
    var in_block_comment = false;
    var pending_section_idx: ?usize = null;
    var pending_depth_before: i32 = 0;
    var pending_is_type = false;

    for (0..line_offsets.len) |li| {
        const raw = lineAt(content, line_offsets, li);
        const trimmed = std.mem.trim(u8, raw, " \t");
        const depth_before = brace_depth;
        const delta = scanBraces(raw, kind, &in_block_comment);
        const depth_after = brace_depth + delta.net;

        const parsed_opt: ?DeclMatch = if (sections.items.len < max_sections and trimmed.len > 0 and !isLineComment(trimmed)) switch (kind) {
            .zig => parseZigDecl(trimmed),
            .rust => parseRustDecl(trimmed),
            .go => parseGoDecl(trimmed),
            .js_ts => parseJsTsDecl(trimmed),
            .c_like => parseCLikeDecl(trimmed, depth_before, delta.saw_open),
            else => null,
        } else null;

        // If a multi-line signature just opened its '{', bind its closing depth now.
        // If a new declaration starts first, close the prior bodyless declaration.
        if (pending_section_idx) |pidx| {
            if (parsed_opt != null) {
                sections.items[pidx].end_line = li;
                pending_section_idx = null;
            } else if (delta.saw_open) {
                if (open_len < open_scopes.len) {
                    open_scopes[open_len] = .{
                        .section_idx = pidx,
                        .close_depth = pending_depth_before,
                        .is_type = pending_is_type,
                        .type_name = sections.items[pidx].name,
                    };
                    open_len += 1;
                }
                pending_section_idx = null;
            } else if (li > sections.items[pidx].start_line + 12 or std.mem.indexOfScalar(u8, trimmed, ';') != null) {
                // Declaration without body (extern/prototype/type alias).
                sections.items[pidx].end_line = li + 1;
                pending_section_idx = null;
            }
        }

        if (parsed_opt) |decl| {
            const enclosing_type = currentTypePrefix(open_scopes[0..open_len]);
            const full_name = if (decl.kind == .function and enclosing_type != null and std.mem.indexOfScalar(u8, decl.name, '.') == null)
                try qualifiedNameAlloc(allocator, enclosing_type.?, decl.name)
            else
                try allocator.dupe(u8, clipUtf8(decl.name, max_name_bytes));
            errdefer allocator.free(full_name);

            const sec_idx = sections.items.len;
            try sections.append(allocator, .{
                .kind = decl.kind,
                .name = full_name,
                .start_line = li,
                .end_line = li + 1,
            });

            if (delta.saw_open) {
                if (depth_after <= depth_before) {
                    // Single-line body: `{ ... }`
                    sections.items[sec_idx].end_line = li + 1;
                } else if (open_len < open_scopes.len) {
                    open_scopes[open_len] = .{
                        .section_idx = sec_idx,
                        .close_depth = depth_before,
                        .is_type = decl.kind == .type_decl,
                        .type_name = sections.items[sec_idx].name,
                    };
                    open_len += 1;
                }
            } else if (decl.expects_body and std.mem.indexOfScalar(u8, trimmed, ';') == null) {
                pending_section_idx = sec_idx;
                pending_depth_before = depth_before;
                pending_is_type = decl.kind == .type_decl;
            }
        }

        brace_depth = @max(@as(i32, 0), depth_after);

        // Close any open scopes whose brace depth returned to their entry depth.
        while (open_len > 0 and brace_depth <= open_scopes[open_len - 1].close_depth) {
            const closed = open_scopes[open_len - 1];
            open_len -= 1;
            sections.items[closed.section_idx].end_line = li + 1;
        }
    }

    // Close any remaining unclosed scopes at EOF.
    for (open_scopes[0..open_len]) |sc| {
        sections.items[sc.section_idx].end_line = line_offsets.len;
    }

    return sections.toOwnedSlice(allocator);
}

fn currentTypePrefix(scopes: []const OpenScope) ?[]const u8 {
    var i = scopes.len;
    while (i > 0) {
        i -= 1;
        if (scopes[i].is_type) return scopes[i].type_name;
    }
    return null;
}

fn qualifiedNameAlloc(allocator: std.mem.Allocator, prefix: []const u8, name: []const u8) ![]u8 {
    const raw = try allocator.print("{s}.{s}", .{ prefix, name });
    if (raw.len <= max_name_bytes) return raw;
    defer allocator.free(raw);
    return allocator.dupe(u8, clipUtf8(raw, max_name_bytes));
}

const BraceScan = struct {
    net: i32 = 0,
    saw_open: bool = false,
};

fn scanBraces(line: []const u8, kind: ContentKind, in_block_comment: *bool) BraceScan {
    var res: BraceScan = .{};
    var i: usize = 0;
    var quote: u8 = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (in_block_comment.*) {
            if (c == '*' and i + 1 < line.len and line[i + 1] == '/') {
                in_block_comment.* = false;
                i += 1;
            }
            continue;
        }
        if (quote != 0) {
            if (c == '\\' and i + 1 < line.len) {
                i += 1;
                continue;
            }
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '/' and i + 1 < line.len) {
            if (line[i + 1] == '/') break;
            if (line[i + 1] == '*') {
                in_block_comment.* = true;
                i += 1;
                continue;
            }
        }
        if (c == '\'' and kind == .rust) {
            // Distinguish Rust character literals ('a', '\n', '\u{1F600}') from lifetimes ('a, 'static, '_).
            if (i + 2 < line.len and line[i + 1] != '\'' and line[i + 1] != '\\' and line[i + 2] == '\'') {
                i += 2;
                continue;
            }
            if (i + 2 < line.len and line[i + 1] == '\\') {
                const limit = @min(line.len, i + 12);
                var j = i + 2;
                while (j < limit) : (j += 1) {
                    if (line[j] == '\'') {
                        i = j;
                        break;
                    }
                }
                continue;
            }
            continue;
        }
        if (c == '"' or c == '\'' or c == '`') {
            quote = c;
            continue;
        }
        if (c == '{') {
            res.net += 1;
            res.saw_open = true;
        } else if (c == '}') {
            res.net -= 1;
        }
    }
    return res;
}

const DeclMatch = struct {
    kind: SectionKind,
    name: []const u8,
    expects_body: bool = true,
};

fn isLineComment(trimmed: []const u8) bool {
    return std.mem.startsWith(u8, trimmed, "//") or std.mem.startsWith(u8, trimmed, "/*") or std.mem.startsWith(u8, trimmed, "*");
}

fn parseZigDecl(trimmed: []const u8) ?DeclMatch {
    if (std.mem.startsWith(u8, trimmed, "test \"")) {
        const rest = trimmed["test \"".len..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse rest.len;
        if (end > 0) return .{ .kind = .test_block, .name = rest[0..end] };
        return null;
    }
    var rest = trimmed;
    if (std.mem.startsWith(u8, rest, "pub ")) rest = std.mem.trimStart(u8, rest[4..], " \t");
    if (std.mem.startsWith(u8, rest, "export ")) rest = std.mem.trimStart(u8, rest[7..], " \t");
    if (std.mem.startsWith(u8, rest, "inline ")) rest = std.mem.trimStart(u8, rest[7..], " \t");
    if (std.mem.startsWith(u8, rest, "fn ")) {
        const name = readIdent(std.mem.trimStart(u8, rest[3..], " \t"));
        if (name.len > 0) return .{ .kind = .function, .name = name };
        return null;
    }
    if (std.mem.startsWith(u8, rest, "const ")) {
        const after_const = std.mem.trimStart(u8, rest[6..], " \t");
        const name = readIdent(after_const);
        if (name.len == 0) return null;
        const eq = std.mem.indexOfScalar(u8, after_const[name.len..], '=') orelse return null;
        const rhs = std.mem.trimStart(u8, after_const[name.len + eq + 1 ..], " \t");
        if (isZigTypeRhs(rhs)) return .{ .kind = .type_decl, .name = name };
    }
    return null;
}

fn isZigTypeRhs(rhs: []const u8) bool {
    inline for (.{ "struct", "enum", "union", "packed struct", "extern struct", "packed union", "extern union" }) |kw| {
        if (std.mem.startsWith(u8, rhs, kw)) {
            if (rhs.len == kw.len) return true;
            const next = rhs[kw.len];
            if (next == ' ' or next == '{' or next == '(') return true;
        }
    }
    return false;
}

fn parseRustDecl(trimmed: []const u8) ?DeclMatch {
    var rest = trimmed;
    if (std.mem.startsWith(u8, rest, "pub(")) {
        const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
    } else if (std.mem.startsWith(u8, rest, "pub ")) {
        rest = std.mem.trimStart(u8, rest[4..], " \t");
    }
    if (std.mem.startsWith(u8, rest, "async ")) rest = std.mem.trimStart(u8, rest[6..], " \t");
    if (std.mem.startsWith(u8, rest, "unsafe ")) rest = std.mem.trimStart(u8, rest[7..], " \t");
    if (std.mem.startsWith(u8, rest, "fn ")) {
        const name = readIdent(std.mem.trimStart(u8, rest[3..], " \t"));
        if (name.len > 0) return .{ .kind = .function, .name = name };
    }
    inline for (.{ "struct ", "enum ", "trait ", "mod " }) |kw| {
        if (std.mem.startsWith(u8, rest, kw)) {
            const name = readIdent(std.mem.trimStart(u8, rest[kw.len..], " \t"));
            if (name.len > 0) return .{ .kind = .type_decl, .name = name };
        }
    }
    if (std.mem.startsWith(u8, rest, "impl")) {
        const after = std.mem.trimStart(u8, rest[4..], " \t");
        if (after.len > 0 and (after[0] == '<' or std.ascii.isAlphabetic(after[0]))) {
            const body_start = std.mem.indexOfScalar(u8, after, '{') orelse after.len;
            const header = std.mem.trim(u8, after[0..body_start], " \t");
            if (header.len > 0) return .{ .kind = .type_decl, .name = header };
        }
    }
    return null;
}

fn parseGoDecl(trimmed: []const u8) ?DeclMatch {
    if (std.mem.startsWith(u8, trimmed, "func ")) {
        var rest = std.mem.trimStart(u8, trimmed[5..], " \t");
        if (rest.len > 0 and rest[0] == '(') {
            const close = std.mem.indexOfScalar(u8, rest, ')') orelse return null;
            rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
        }
        const name = readIdent(rest);
        if (name.len > 0) return .{ .kind = .function, .name = name };
    }
    if (std.mem.startsWith(u8, trimmed, "type ")) {
        const rest = std.mem.trimStart(u8, trimmed[5..], " \t");
        const name = readIdent(rest);
        if (name.len > 0) {
            const after_name = std.mem.trimStart(u8, rest[name.len..], " \t");
            const has_brace_body = std.mem.indexOf(u8, after_name, "struct") != null or
                std.mem.indexOf(u8, after_name, "interface") != null or
                std.mem.indexOfScalar(u8, after_name, '{') != null;
            return .{ .kind = .type_decl, .name = name, .expects_body = has_brace_body };
        }
    }
    return null;
}

fn parseJsTsDecl(trimmed: []const u8) ?DeclMatch {
    var rest = trimmed;
    if (std.mem.startsWith(u8, rest, "export ")) rest = std.mem.trimStart(u8, rest[7..], " \t");
    if (std.mem.startsWith(u8, rest, "default ")) rest = std.mem.trimStart(u8, rest[8..], " \t");
    if (std.mem.startsWith(u8, rest, "declare ")) rest = std.mem.trimStart(u8, rest[8..], " \t");
    if (std.mem.startsWith(u8, rest, "abstract ")) rest = std.mem.trimStart(u8, rest[9..], " \t");
    if (std.mem.startsWith(u8, rest, "async ")) rest = std.mem.trimStart(u8, rest[6..], " \t");

    if (std.mem.startsWith(u8, rest, "function ")) {
        var after = std.mem.trimStart(u8, rest[9..], " \t");
        if (after.len > 0 and after[0] == '*') after = std.mem.trimStart(u8, after[1..], " \t");
        const name = readIdent(after);
        if (name.len > 0) return .{ .kind = .function, .name = name };
    }
    inline for (.{ "class ", "interface ", "type ", "enum " }) |kw| {
        if (std.mem.startsWith(u8, rest, kw)) {
            const after_kw = std.mem.trimStart(u8, rest[kw.len..], " \t");
            const name = readIdent(after_kw);
            if (name.len > 0) {
                const expects = if (std.mem.eql(u8, kw, "type "))
                    std.mem.indexOfScalar(u8, after_kw, '{') != null
                else
                    true;
                return .{ .kind = .type_decl, .name = name, .expects_body = expects };
            }
        }
    }
    if (std.mem.startsWith(u8, rest, "const ") or std.mem.startsWith(u8, rest, "let ")) {
        const kw_len: usize = if (std.mem.startsWith(u8, rest, "const ")) 6 else 4;
        const after = std.mem.trimStart(u8, rest[kw_len..], " \t");
        const name = readIdent(after);
        if (name.len > 0 and std.mem.indexOf(u8, after, "=>") != null) {
            return .{ .kind = .function, .name = name };
        }
    }
    return null;
}

fn parseCLikeDecl(trimmed: []const u8, depth_before: i32, saw_open: bool) ?DeclMatch {
    if (trimmed[0] == '#') return null;
    inline for (.{ "class ", "struct ", "enum ", "interface " }) |kw| {
        if (std.mem.indexOf(u8, trimmed, kw)) |pos| {
            if (pos == 0 or trimmed[pos - 1] == ' ') {
                const name = readIdent(std.mem.trimStart(u8, trimmed[pos + kw.len ..], " \t"));
                if (name.len > 0) return .{ .kind = .type_decl, .name = name };
            }
        }
    }
    if (depth_before <= 1 and saw_open) {
        const lparen = std.mem.indexOfScalar(u8, trimmed, '(') orelse return null;
        if (lparen == 0) return null;
        // Walk backward from '(' to grab the function identifier.
        var end = lparen;
        while (end > 0 and (trimmed[end - 1] == ' ' or trimmed[end - 1] == '\t')) : (end -= 1) {}
        var start = end;
        while (start > 0 and isIdentChar(trimmed[start - 1])) : (start -= 1) {}
        const name = trimmed[start..end];
        if (name.len == 0) return null;
        inline for (.{ "if", "for", "while", "switch", "catch", "return", "else", "sizeof" }) |ctrl| {
            if (std.mem.eql(u8, name, ctrl)) return null;
        }
        return .{ .kind = .function, .name = name };
    }
    return null;
}

fn extractPythonAlloc(
    allocator: std.mem.Allocator,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer {
        for (sections.items) |*s| s.deinit(allocator);
        sections.deinit(allocator);
    }

    const PyScope = struct {
        section_idx: usize,
        indent: usize,
        is_class: bool,
        class_name: []const u8,
    };
    var stack: [32]PyScope = undefined;
    var stack_len: usize = 0;

    for (0..line_offsets.len) |li| {
        const raw = lineAt(content, line_offsets, li);
        const trimmed = std.mem.trim(u8, raw, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        var indent: usize = 0;
        for (raw) |c| {
            if (c == ' ') indent += 1 else if (c == '\t') indent += 4 else break;
        }

        while (stack_len > 0 and indent <= stack[stack_len - 1].indent) {
            const closed = stack[stack_len - 1];
            stack_len -= 1;
            sections.items[closed.section_idx].end_line = li;
        }

        if (sections.items.len >= max_sections) continue;

        var kind: ?SectionKind = null;
        var raw_name: []const u8 = "";
        if (std.mem.startsWith(u8, trimmed, "class ")) {
            raw_name = readIdent(std.mem.trimStart(u8, trimmed[6..], " \t"));
            if (raw_name.len > 0) kind = .type_decl;
        } else if (std.mem.startsWith(u8, trimmed, "def ")) {
            raw_name = readIdent(std.mem.trimStart(u8, trimmed[4..], " \t"));
            if (raw_name.len > 0) kind = .function;
        } else if (std.mem.startsWith(u8, trimmed, "async def ")) {
            raw_name = readIdent(std.mem.trimStart(u8, trimmed[10..], " \t"));
            if (raw_name.len > 0) kind = .function;
        }

        if (kind) |k| {
            var class_prefix: ?[]const u8 = null;
            if (k == .function) {
                var si = stack_len;
                while (si > 0) {
                    si -= 1;
                    if (stack[si].is_class) {
                        class_prefix = stack[si].class_name;
                        break;
                    }
                }
            }
            const full_name = if (class_prefix) |cls|
                try qualifiedNameAlloc(allocator, cls, raw_name)
            else
                try allocator.dupe(u8, clipUtf8(raw_name, max_name_bytes));
            errdefer allocator.free(full_name);

            const sec_idx = sections.items.len;
            try sections.append(allocator, .{
                .kind = k,
                .name = full_name,
                .start_line = li,
                .end_line = line_offsets.len,
            });
            if (stack_len < stack.len) {
                stack[stack_len] = .{
                    .section_idx = sec_idx,
                    .indent = indent,
                    .is_class = k == .type_decl,
                    .class_name = sections.items[sec_idx].name,
                };
                stack_len += 1;
            }
        }
    }

    for (stack[0..stack_len]) |sc| {
        sections.items[sc.section_idx].end_line = line_offsets.len;
    }
    return sections.toOwnedSlice(allocator);
}

const MdHeading = struct { level: usize, title: []const u8 };

fn parseMarkdownHeading(trimmed: []const u8) ?MdHeading {
    if (trimmed.len < 3 or trimmed[0] != '#') return null;
    var lvl: usize = 0;
    while (lvl < trimmed.len and lvl < 6 and trimmed[lvl] == '#') : (lvl += 1) {}
    if (lvl == 0 or lvl >= trimmed.len or trimmed[lvl] != ' ') return null;
    const title = std.mem.trim(u8, trimmed[lvl + 1 ..], " \t#");
    if (title.len == 0) return null;
    return .{ .level = lvl, .title = title };
}

fn extractMarkdownAlloc(
    allocator: std.mem.Allocator,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer {
        for (sections.items) |*s| s.deinit(allocator);
        sections.deinit(allocator);
    }

    const OpenHeading = struct { section_idx: usize, level: usize };
    var stack: [8]OpenHeading = undefined;
    var stack_len: usize = 0;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;

    for (0..line_offsets.len) |li| {
        const trimmed = std.mem.trim(u8, lineAt(content, line_offsets, li), " \t");
        if (trimmed.len >= 3 and (trimmed[0] == '`' or trimmed[0] == '~')) {
            const ch = trimmed[0];
            var run: usize = 0;
            while (run < trimmed.len and trimmed[run] == ch) : (run += 1) {}
            if (run >= 3) {
                const rest = std.mem.trim(u8, trimmed[run..], " \t");
                if (fence_char == 0) {
                    // CommonMark: backtick fence info strings cannot contain backticks.
                    if (ch != '`' or std.mem.indexOfScalar(u8, rest, '`') == null) {
                        fence_char = ch;
                        fence_len = run;
                        continue;
                    }
                } else if (ch == fence_char and run >= fence_len and rest.len == 0) {
                    fence_char = 0;
                    fence_len = 0;
                    continue;
                }
            }
        }
        if (fence_char != 0) continue;

        const heading = parseMarkdownHeading(trimmed) orelse continue;
        while (stack_len > 0 and stack[stack_len - 1].level >= heading.level) {
            const closed = stack[stack_len - 1];
            stack_len -= 1;
            sections.items[closed.section_idx].end_line = li;
        }
        if (sections.items.len >= max_sections) continue;
        const name = try allocator.dupe(u8, clipUtf8(heading.title, max_name_bytes));
        errdefer allocator.free(name);

        const idx = sections.items.len;
        try sections.append(allocator, .{
            .kind = .heading,
            .name = name,
            .start_line = li,
            .end_line = line_offsets.len,
        });
        if (stack_len < stack.len) {
            stack[stack_len] = .{ .section_idx = idx, .level = heading.level };
            stack_len += 1;
        }
    }

    for (stack[0..stack_len]) |sc| {
        sections.items[sc.section_idx].end_line = line_offsets.len;
    }
    return sections.toOwnedSlice(allocator);
}

fn extractDiffAlloc(
    allocator: std.mem.Allocator,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer {
        for (sections.items) |*s| s.deinit(allocator);
        sections.deinit(allocator);
    }

    var active_file: ?usize = null;
    var active_hunk: ?usize = null;

    for (0..line_offsets.len) |li| {
        const line = lineAt(content, line_offsets, li);
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (active_hunk) |hi| {
                sections.items[hi].end_line = li;
                active_hunk = null;
            }
            if (active_file) |fi| sections.items[fi].end_line = li;
            if (sections.items.len >= max_sections) {
                active_file = null;
                continue;
            }
            const rest = line["diff --git ".len..];
            const b_pos = std.mem.indexOf(u8, rest, " b/");
            const raw_name = if (b_pos) |p| rest[p + 3 ..] else rest;
            const name = try allocator.dupe(u8, clipUtf8(raw_name, max_name_bytes));
            errdefer allocator.free(name);
            active_file = sections.items.len;
            try sections.append(allocator, .{
                .kind = .diff_file,
                .name = name,
                .start_line = li,
                .end_line = line_offsets.len,
            });
        } else if (std.mem.startsWith(u8, line, "@@ ")) {
            if (active_hunk) |hi| sections.items[hi].end_line = li;
            if (sections.items.len >= max_sections) {
                active_hunk = null;
                continue;
            }
            const close = std.mem.indexOfPos(u8, line, 3, "@@") orelse line.len;
            const tail = if (close + 2 < line.len) std.mem.trim(u8, line[close + 2 ..], " \t") else "";
            const label_raw = if (tail.len > 0) tail else line[0..@min(line.len, close + 2)];
            const name = try allocator.dupe(u8, clipUtf8(label_raw, max_name_bytes));
            errdefer allocator.free(name);
            active_hunk = sections.items.len;
            try sections.append(allocator, .{
                .kind = .diff_hunk,
                .name = name,
                .start_line = li,
                .end_line = line_offsets.len,
            });
        }
    }
    return sections.toOwnedSlice(allocator);
}

fn extractJsonAlloc(
    allocator: std.mem.Allocator,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer {
        for (sections.items) |*s| s.deinit(allocator);
        sections.deinit(allocator);
    }

    var obj_depth: i32 = 0;
    var arr_depth: i32 = 0;
    var active_key: ?usize = null;
    for (0..line_offsets.len) |li| {
        const raw = lineAt(content, line_offsets, li);
        const line_base = line_offsets[li];
        var i: usize = 0;
        while (i < raw.len) {
            const c = raw[i];
            if (c == '"') {
                const quote_col = i;
                const key_start = i + 1;
                i += 1;
                while (i < raw.len) : (i += 1) {
                    if (raw[i] == '\\' and i + 1 < raw.len) {
                        i += 1;
                        continue;
                    }
                    if (raw[i] == '"') break;
                }
                const key_end = i;
                if (i < raw.len) i += 1; // skip closing '"'
                if (obj_depth == 1 and arr_depth == 0) {
                    var look = i;
                    while (look < raw.len and (raw[look] == ' ' or raw[look] == '\t')) : (look += 1) {}
                    if (look < raw.len and raw[look] == ':') {
                        if (active_key) |ki| {
                            sections.items[ki].end_line = if (li > sections.items[ki].start_line) li else li + 1;
                            sections.items[ki].byte_end = line_base + quote_col;
                        }
                        if (sections.items.len < max_sections and key_end > key_start) {
                            const key = raw[key_start..key_end];
                            const name = try allocator.dupe(u8, clipUtf8(key, max_name_bytes));
                            errdefer allocator.free(name);
                            active_key = sections.items.len;
                            try sections.append(allocator, .{
                                .kind = .json_key,
                                .name = name,
                                .start_line = li,
                                .end_line = line_offsets.len,
                                .byte_start = line_base + quote_col,
                                .byte_end = content.len,
                            });
                        } else {
                            active_key = null;
                        }
                        i = look + 1;
                        continue;
                    }
                }
                continue;
            }
            if (c == ',' and obj_depth == 1 and arr_depth == 0) {
                if (active_key) |ki| {
                    sections.items[ki].end_line = li + 1;
                    sections.items[ki].byte_end = line_base + i;
                    active_key = null;
                }
            } else if (c == '{') {
                obj_depth += 1;
            } else if (c == '}') {
                if (obj_depth == 1 and arr_depth == 0) {
                    if (active_key) |ki| {
                        sections.items[ki].end_line = li + 1;
                        sections.items[ki].byte_end = line_base + i;
                        active_key = null;
                    }
                }
                obj_depth = @max(@as(i32, 0), obj_depth - 1);
            } else if (c == '[') {
                arr_depth += 1;
            } else if (c == ']') {
                arr_depth = @max(@as(i32, 0), arr_depth - 1);
            }
            i += 1;
        }
    }
    return sections.toOwnedSlice(allocator);
}

fn extractDiagnosticsAlloc(
    allocator: std.mem.Allocator,
    content: []const u8,
    line_offsets: []const usize,
) ![]Section {
    var sections: std.ArrayList(Section) = .empty;
    errdefer {
        for (sections.items) |*s| s.deinit(allocator);
        sections.deinit(allocator);
    }

    var li: usize = 0;
    while (li < line_offsets.len and sections.items.len < max_sections) : (li += 1) {
        const trimmed = std.mem.trim(u8, lineAt(content, line_offsets, li), " \t");
        if (trimmed.len == 0 or !isDiagnosticHeader(trimmed)) continue;
        // Group up to 24 contiguous context/indented lines following the diagnostic header.
        var end = li + 1;
        const max_end = @min(line_offsets.len, li + 24);
        while (end < max_end) : (end += 1) {
            const next_raw = lineAt(content, line_offsets, end);
            const next_trimmed = std.mem.trim(u8, next_raw, " \t");
            if (next_trimmed.len == 0) break;
            if (isDiagnosticHeader(next_trimmed)) break;
            // Continue while indented or part of stack frame / caret note.
            if (next_raw[0] == ' ' or next_raw[0] == '\t' or
                std.mem.startsWith(u8, next_trimmed, "note:") or
                std.mem.startsWith(u8, next_trimmed, "File \"") or
                std.mem.startsWith(u8, next_trimmed, "at ") or
                std.mem.startsWith(u8, next_trimmed, "^"))
            {
                continue;
            }
            break;
        }
        const name = try allocator.dupe(u8, clipUtf8(trimmed, 80));
        errdefer allocator.free(name);
        try sections.append(allocator, .{
            .kind = .diagnostic,
            .name = name,
            .start_line = li,
            .end_line = end,
        });
        li = end - 1;
    }
    return sections.toOwnedSlice(allocator);
}

fn isDiagnosticHeader(line: []const u8) bool {
    inline for (.{
        "error:",
        "fatal:",
        "panic:",
        "traceback",
        "exception:",
        "failed:",
        "fail ",
        "=== fail",
        "--- fail",
        "assertion",
        "segmentation fault",
    }) |kw| {
        if (containsIgnoreCaseAscii(line, kw)) return true;
    }
    return false;
}

pub fn formatOutlineAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    tool_name: []const u8,
    kind: ContentKind,
    total_lines: usize,
    sections: []const Section,
    start_idx: usize,
    max_items: usize,
    max_bytes: usize,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (sections.len > 0 and start_idx >= sections.len) {
        try out.print(
            allocator,
            "{s} has {d} structural section(s); startLine {d} is past end.\n",
            .{ id, sections.len, start_idx + 1 },
        );
        return out.toOwnedSlice(allocator);
    }
    try out.print(
        allocator,
        "{s} ({s} · {s}, {d} lines, {d} structural section(s)):\n",
        .{ id, tool_name, kind.label(), total_lines, sections.len },
    );
    if (sections.len == 0) {
        try out.appendSlice(allocator, "  (no structural symbols/headings detected; use context_read with startLine/limit)\n");
        return out.toOwnedSlice(allocator);
    }
    const footer_reserve: usize = 128;
    const item_cap = if (max_items == 0) sections.len else max_items;
    var shown: usize = 0;
    var idx = start_idx;
    while (idx < sections.len and shown < item_cap) : (idx += 1) {
        const sec = sections[idx];
        const end_1 = @max(sec.start_line + 1, sec.end_line);
        const est_line_len = sec.kind.label().len + sec.name.len + 32;
        if (max_bytes > 0 and shown > 0 and out.items.len + est_line_len + footer_reserve > max_bytes) {
            break;
        }
        try out.print(allocator, "  {s} {s} (L{d}-L{d})\n", .{
            sec.kind.label(),
            sec.name,
            sec.start_line + 1,
            end_1,
        });
        shown += 1;
    }
    if (idx < sections.len) {
        try out.print(
            allocator,
            "  ... (showing sections {d}-{d} of {d}; pass context_read(id=\"{s}\", outline=true, startLine={d}) for more)\n",
            .{ start_idx + 1, idx, sections.len, id, idx + 1 },
        );
    }
    return out.toOwnedSlice(allocator);
}

/// Splits raw query text into lowercased search terms, additionally decomposing
/// `snake_case` and `camelCase` / `PascalCase` identifiers into sub-tokens so
/// natural queries match compound symbol names.
pub fn splitIdentifierTermsAlloc(allocator: std.mem.Allocator, text: []const u8) ![][]u8 {
    var terms: std.ArrayList([]u8) = .empty;
    errdefer {
        for (terms.items) |t| allocator.free(t);
        terms.deinit(allocator);
    }

    var i: usize = 0;
    while (i < text.len and terms.items.len < 24) {
        while (i < text.len and !isTermByte(text[i])) : (i += 1) {}
        const start = i;
        while (i < text.len and isTermByte(text[i])) : (i += 1) {}
        if (i <= start) continue;

        const raw_tok = text[start..i];
        try appendUniqueLower(allocator, &terms, raw_tok);

        // Split by '_' and camelCase boundaries if compound.
        var sub_start: usize = 0;
        var j: usize = 0;
        while (j < raw_tok.len and terms.items.len < 24) : (j += 1) {
            const c = raw_tok[j];
            if (c == '_') {
                if (j > sub_start and j - sub_start < raw_tok.len) {
                    try appendUniqueLower(allocator, &terms, raw_tok[sub_start..j]);
                }
                sub_start = j + 1;
            } else if (j > sub_start and std.ascii.isUpper(c) and std.ascii.isLower(raw_tok[j - 1])) {
                try appendUniqueLower(allocator, &terms, raw_tok[sub_start..j]);
                sub_start = j;
            }
        }
        if (sub_start > 0 and sub_start < raw_tok.len and terms.items.len < 24) {
            try appendUniqueLower(allocator, &terms, raw_tok[sub_start..]);
        }
    }

    return terms.toOwnedSlice(allocator);
}

fn appendUniqueLower(allocator: std.mem.Allocator, terms: *std.ArrayList([]u8), slice: []const u8) !void {
    if (slice.len == 0 or terms.items.len >= 24) return;
    const lowered = try allocator.alloc(u8, slice.len);
    errdefer allocator.free(lowered);
    for (slice, lowered) |c, *dst| dst.* = std.ascii.toLower(c);
    for (terms.items) |existing| {
        if (std.mem.eql(u8, existing, lowered)) {
            allocator.free(lowered);
            return;
        }
    }
    try terms.append(allocator, lowered);
}

fn readIdent(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and isIdentChar(s[i])) : (i += 1) {}
    return s[0..i];
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$';
}

fn isTermByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn clipUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var n = max_bytes;
    while (n > 0 and (text[n] & 0xc0) == 0x80) : (n -= 1) {}
    return text[0..n];
}

fn eqlIgnoreCaseAscii(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0 or needle_lower.len > haystack.len) return false;
    var i: usize = 0;
    const limit = haystack.len - needle_lower.len;
    while (i <= limit) : (i += 1) {
        var j: usize = 0;
        while (j < needle_lower.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) break;
        }
        if (j == needle_lower.len) return true;
    }
    return false;
}

fn testBuildOffsets(allocator: std.mem.Allocator, text: []const u8) ![]usize {
    var offsets: std.ArrayList(usize) = .empty;
    errdefer offsets.deinit(allocator);
    if (text.len == 0) return offsets.toOwnedSlice(allocator);
    try offsets.append(allocator, 0);
    for (text, 0..) |c, i| {
        if (c == '\n' and i + 1 < text.len) try offsets.append(allocator, i + 1);
    }
    return offsets.toOwnedSlice(allocator);
}

test "structure_index extracts Zig types, qualified methods, and tests" {
    const a = std.testing.allocator;
    const src =
        \\const std = @import("std");
        \\
        \\pub const Store = struct {
        \\    count: usize = 0,
        \\
        \\    pub fn rewindTo(self: *Store, id: usize) void {
        \\        _ = self;
        \\        _ = id;
        \\    }
        \\};
        \\
        \\test "store rewinds cleanly" {
        \\    var s: Store = .{};
        \\    s.rewindTo(1);
        \\}
    ;
    const offsets = try testBuildOffsets(a, src);
    defer a.free(offsets);

    try std.testing.expectEqual(ContentKind.zig, detectKind("read", "src/runtime/checkpoint.zig", src));
    const secs = try extractAlloc(a, .zig, src, offsets);
    defer freeAll(a, secs);

    try std.testing.expectEqual(@as(usize, 3), secs.len);
    try std.testing.expectEqual(SectionKind.type_decl, secs[0].kind);
    try std.testing.expectEqualStrings("Store", secs[0].name);
    try std.testing.expectEqual(@as(usize, 2), secs[0].start_line);
    try std.testing.expectEqual(@as(usize, 10), secs[0].end_line);

    try std.testing.expectEqual(SectionKind.function, secs[1].kind);
    try std.testing.expectEqualStrings("Store.rewindTo", secs[1].name);
    try std.testing.expectEqual(@as(usize, 5), secs[1].start_line);
    try std.testing.expectEqual(@as(usize, 9), secs[1].end_line);

    try std.testing.expectEqual(SectionKind.test_block, secs[2].kind);
    try std.testing.expectEqualStrings("store rewinds cleanly", secs[2].name);
}

test "structure_index extracts Python classes/methods, Markdown headings skipping fences, and unified diffs" {
    const a = std.testing.allocator;

    const py =
        \\class Router:
        \\    def route_model(self, name):
        \\        return name
        \\
        \\def top_level():
        \\    pass
    ;
    const py_off = try testBuildOffsets(a, py);
    defer a.free(py_off);
    const py_secs = try extractAlloc(a, .python, py, py_off);
    defer freeAll(a, py_secs);
    try std.testing.expectEqual(@as(usize, 3), py_secs.len);
    try std.testing.expectEqualStrings("Router", py_secs[0].name);
    try std.testing.expectEqualStrings("Router.route_model", py_secs[1].name);
    try std.testing.expectEqualStrings("top_level", py_secs[2].name);

    const md =
        \\# Title
        \\Intro
        \\```sh
        \\# not a heading
        \\```
        \\## Details
        \\Body
    ;
    const md_off = try testBuildOffsets(a, md);
    defer a.free(md_off);
    const md_secs = try extractAlloc(a, .markdown, md, md_off);
    defer freeAll(a, md_secs);
    try std.testing.expectEqual(@as(usize, 2), md_secs.len);
    try std.testing.expectEqualStrings("Title", md_secs[0].name);
    try std.testing.expectEqualStrings("Details", md_secs[1].name);

    const diff =
        \\diff --git a/src/a.zig b/src/a.zig
        \\--- a/src/a.zig
        \\+++ b/src/a.zig
        \\@@ -1,3 +1,4 @@ pub fn alpha()
        \\+line
    ;
    const d_off = try testBuildOffsets(a, diff);
    defer a.free(d_off);
    try std.testing.expectEqual(ContentKind.diff, detectKind("bash", "git diff", diff));
    const d_secs = try extractAlloc(a, .diff, diff, d_off);
    defer freeAll(a, d_secs);
    try std.testing.expectEqual(@as(usize, 2), d_secs.len);
    try std.testing.expectEqual(SectionKind.diff_file, d_secs[0].kind);
    try std.testing.expectEqualStrings("src/a.zig", d_secs[0].name);
    try std.testing.expectEqual(SectionKind.diff_hunk, d_secs[1].kind);
    try std.testing.expectEqualStrings("pub fn alpha()", d_secs[1].name);
}

test "splitIdentifierTermsAlloc decomposes camelCase and snake_case" {
    const a = std.testing.allocator;
    const terms = try splitIdentifierTermsAlloc(a, "rewindBranch branch_rollback");
    defer {
        for (terms) |t| a.free(t);
        a.free(terms);
    }
    var saw_rewind = false;
    var saw_branch = false;
    var saw_rollback = false;
    for (terms) |t| {
        if (std.mem.eql(u8, t, "rewind")) saw_rewind = true;
        if (std.mem.eql(u8, t, "branch")) saw_branch = true;
        if (std.mem.eql(u8, t, "rollback")) saw_rollback = true;
    }
    try std.testing.expect(saw_rewind and saw_branch and saw_rollback);
}

test "structure_index handles Go bodyless types, Rust lifetimes, Markdown fences/H6, minified JSON, :line paths, and OOM" {
    const a = std.testing.allocator;

    // 1. Path hints with :line / :line:col (POSIX + Windows drive + spaces + command prefix).
    try std.testing.expectEqual(ContentKind.zig, detectKind("read", "src/foo.zig:10", ""));
    try std.testing.expectEqual(ContentKind.zig, detectKind("read", "C:\\work\\foo.zig:10:5", ""));
    try std.testing.expectEqual(ContentKind.python, detectKind("read", "C:\\My Folder\\src.py", ""));
    try std.testing.expectEqual(ContentKind.zig, detectKind("read", "/tmp/my dir/app.zig:12:3", ""));
    try std.testing.expectEqual(ContentKind.rust, detectKind("bash", "cat src/app.rs", ""));

    // 2. Go bodyless type alias does not steal the next function's opening brace.
    const go_src =
        \\package main
        \\type ID int
        \\func doIt() int {
        \\    return 42
        \\}
    ;
    const go_off = try testBuildOffsets(a, go_src);
    defer a.free(go_off);
    const go_secs = try extractAlloc(a, .go, go_src, go_off);
    defer freeAll(a, go_secs);
    try std.testing.expectEqual(@as(usize, 2), go_secs.len);
    try std.testing.expectEqualStrings("ID", go_secs[0].name);
    try std.testing.expectEqualStrings("doIt", go_secs[1].name);

    // 3. Rust lifetimes ('a, 'static) do not swallow opening braces as single-quoted strings.
    const rs_src =
        \\pub struct Holder<'a> {
        \\    pub data: &'a str,
        \\}
        \\pub fn read_ref<'a>(h: &'a Holder<'a>) -> &'a str {
        \\    h.data
        \\}
    ;
    const rs_off = try testBuildOffsets(a, rs_src);
    defer a.free(rs_off);
    const rs_secs = try extractAlloc(a, .rust, rs_src, rs_off);
    defer freeAll(a, rs_secs);
    try std.testing.expectEqual(@as(usize, 2), rs_secs.len);
    try std.testing.expectEqualStrings("Holder", rs_secs[0].name);
    try std.testing.expectEqual(@as(usize, 3), rs_secs[0].end_line);
    try std.testing.expectEqualStrings("read_ref", rs_secs[1].name);

    // 4. Markdown fence length/delimiter matching + H5/H6 support.
    const md_src =
        \\# Top
        \\````markdown
        \\```
        \\~~~
        \\## Fake Heading Inside Fence
        \\````
        \\##### Deep Five
        \\###### Deep Six
    ;
    const md_off = try testBuildOffsets(a, md_src);
    defer a.free(md_off);
    const md_secs = try extractAlloc(a, .markdown, md_src, md_off);
    defer freeAll(a, md_secs);
    try std.testing.expectEqual(@as(usize, 3), md_secs.len);
    try std.testing.expectEqualStrings("Top", md_secs[0].name);
    try std.testing.expectEqualStrings("Deep Five", md_secs[1].name);
    try std.testing.expectEqualStrings("Deep Six", md_secs[2].name);

    // 5. Minified single-line JSON extracts top-level keys only.
    const min_json = "{\"alpha\":1,\"beta\":{\"nested\":2},\"gamma\":[{\"inner\":3}],\"delta\":\"ok\"}";
    const json_off = try testBuildOffsets(a, min_json);
    defer a.free(json_off);
    const json_secs = try extractAlloc(a, .json, min_json, json_off);
    defer freeAll(a, json_secs);
    try std.testing.expectEqual(@as(usize, 4), json_secs.len);
    try std.testing.expectEqualStrings("alpha", json_secs[0].name);
    try std.testing.expectEqualStrings("beta", json_secs[1].name);
    try std.testing.expectEqualStrings("gamma", json_secs[2].name);
    try std.testing.expectEqualStrings("delta", json_secs[3].name);

    // 6. OOM rollback in splitIdentifierTermsAlloc leaks nothing.
    var fail_idx: usize = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = splitIdentifierTermsAlloc(fa.allocator(), "resolveFallbackChain snake_case_token");
        if (res) |terms| {
            for (terms) |t| fa.allocator().free(t);
            fa.allocator().free(terms);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
