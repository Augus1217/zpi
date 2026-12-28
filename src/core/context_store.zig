//! Session-scoped off-context index and BM25 search engine for Context Mode.
//!
//! Large tool outputs (`bash`, `read`, `grep`, `find`, `web_fetch`, `code_exec`,
//! MCP tools, etc.) are indexed in memory with an O(1) line-offset table so the
//! conversation receives a compact structured digest + handle (`ctx_N`) instead
//! of flooding the context window or discarding details via truncation.
//! The model can retrieve exact snippets on demand via `context_search` and
//! `context_read`.
const std = @import("std");
const builtin = @import("builtin");
const is_wasm = builtin.target.cpu.arch.isWasm();
const agent = if (is_wasm) struct {} else @import("agent");
const context_budget = @import("context_budget");
pub const structure_index = @import("structure_index");

const StoreIo = if (is_wasm) void else std.Io;
const StoreMutex = if (is_wasm) struct {
    pub const init: @This() = .{};
    pub fn lockUncancelable(_: *@This(), _: void) void {}
    pub fn unlock(_: *@This(), _: void) void {}
} else std.Io.Mutex;

pub const Mode = enum {
    off,
    auto,
    on,

    pub fn parse(value: []const u8) ?Mode {
        if (std.mem.eql(u8, value, "off")) return .off;
        if (std.mem.eql(u8, value, "auto")) return .auto;
        if (std.mem.eql(u8, value, "on")) return .on;
        return null;
    }

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .off => "off",
            .auto => "auto",
            .on => "on",
        };
    }
};

pub const Policy = struct {
    mode: Mode = .auto,
    /// Minimum output bytes to trigger indexing in `auto` mode (16 KiB ≈ 4.5k tokens).
    threshold_bytes: usize = 16 * 1024,
    /// Minimum output bytes to trigger indexing in aggressive `on` mode (4 KiB ≈ 1.1k tokens).
    on_threshold_bytes: usize = 4 * 1024,
    /// UTF-8 safe leading bytes kept verbatim in the digest.
    preview_head_bytes: usize = 1200,
    /// UTF-8 safe trailing bytes kept verbatim in the digest.
    preview_tail_bytes: usize = 600,
    /// Maximum stored entries per session before FIFO eviction.
    max_entries: usize = 128,
    /// Maximum aggregate raw bytes stored per session (32 MiB).
    max_total_bytes: usize = 32 * 1024 * 1024,

    pub fn effectiveThreshold(self: Policy) ?usize {
        return switch (self.mode) {
            .off => null,
            .auto => @max(@as(usize, 1024), self.threshold_bytes),
            .on => @max(@as(usize, 1024), @min(self.on_threshold_bytes, self.threshold_bytes)),
        };
    }
};

pub const Stats = struct {
    mode: Mode = .auto,
    threshold_bytes: usize = 16 * 1024,
    indexed_count: usize = 0,
    active_entries: usize = 0,
    active_raw_bytes: usize = 0,
    raw_bytes_total: u64 = 0,
    digest_bytes_total: u64 = 0,
    bytes_saved_total: u64 = 0,
    tokens_saved_estimate: u64 = 0,
    search_calls: u64 = 0,
    read_calls: u64 = 0,
};

pub const EntrySummary = struct {
    id: []u8,
    tool_name: []u8,
    hint: []u8,
    raw_bytes: usize,
    digest_bytes: usize,
    line_count: usize,
    is_error: bool,
};

const Entry = struct {
    id: []u8,
    tool_name: []u8,
    hint: []u8,
    content: []u8,
    line_offsets: []usize,
    content_kind: structure_index.ContentKind = .plain,
    sections: []structure_index.Section = &.{},
    raw_bytes: usize,
    digest_bytes: usize,
    is_error: bool,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.tool_name);
        allocator.free(self.hint);
        allocator.free(self.content);
        allocator.free(self.line_offsets);
        structure_index.freeAll(allocator, self.sections);
    }

    const ByteRange = struct {
        start: usize,
        end: usize,
    };

    fn lineCount(self: *const Entry) usize {
        return self.line_offsets.len;
    }

    fn lineByteRange(self: *const Entry, idx: usize) ByteRange {
        if (idx >= self.line_offsets.len) return .{ .start = self.content.len, .end = self.content.len };
        const start = self.line_offsets[idx];
        var end = if (idx + 1 < self.line_offsets.len) self.line_offsets[idx + 1] else self.content.len;
        if (end > start and self.content[end - 1] == '\n') end -= 1;
        if (end > start and self.content[end - 1] == '\r') end -= 1;
        return .{ .start = start, .end = end };
    }

    fn lineSliceBounds(self: *const Entry, idx: usize, byte_start: ?usize, byte_end: ?usize) ByteRange {
        const lr = self.lineByteRange(idx);
        const lo = if (byte_start) |bs| @max(lr.start, bs) else lr.start;
        const hi = if (byte_end) |be| @min(lr.end, be) else lr.end;
        if (lo >= hi) return .{ .start = lo, .end = lo };
        return .{ .start = lo, .end = hi };
    }

    fn lineSliceWithinBounds(self: *const Entry, idx: usize, byte_start: ?usize, byte_end: ?usize) []const u8 {
        const r = self.lineSliceBounds(idx, byte_start, byte_end);
        return self.content[r.start..r.end];
    }

    /// 0-indexed line slice without trailing '\r' or '\n'.
    fn lineText(self: *const Entry, idx: usize) []const u8 {
        const r = self.lineByteRange(idx);
        return self.content[r.start..r.end];
    }
};

pub const ContextStore = struct {
    allocator: std.mem.Allocator,
    io: StoreIo,
    mutex: StoreMutex = .init,
    policy: Policy = .{},
    entries: std.ArrayList(Entry) = .empty,
    next_id: u64 = 1,
    active_raw_bytes: usize = 0,
    indexed_count: usize = 0,
    raw_bytes_total: u64 = 0,
    digest_bytes_total: u64 = 0,
    bytes_saved_total: u64 = 0,
    tokens_saved_estimate: u64 = 0,
    search_calls: u64 = 0,
    read_calls: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: StoreIo, policy: Policy) ContextStore {
        return .{
            .allocator = allocator,
            .io = io,
            .policy = policy,
        };
    }

    pub fn deinit(self: *ContextStore) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    pub fn clear(self: *ContextStore) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.active_raw_bytes = 0;
        self.next_id = 1;
        self.indexed_count = 0;
        self.raw_bytes_total = 0;
        self.digest_bytes_total = 0;
        self.bytes_saved_total = 0;
        self.tokens_saved_estimate = 0;
        self.search_calls = 0;
        self.read_calls = 0;
    }

    pub fn setPolicy(self: *ContextStore, policy: Policy) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.policy = policy;
    }

    pub fn setMode(self: *ContextStore, mode: Mode) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.policy.mode = mode;
    }

    pub fn stats(self: *ContextStore) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .mode = self.policy.mode,
            .threshold_bytes = self.policy.effectiveThreshold() orelse self.policy.threshold_bytes,
            .indexed_count = self.indexed_count,
            .active_entries = self.entries.items.len,
            .active_raw_bytes = self.active_raw_bytes,
            .raw_bytes_total = self.raw_bytes_total,
            .digest_bytes_total = self.digest_bytes_total,
            .bytes_saved_total = self.bytes_saved_total,
            .tokens_saved_estimate = self.tokens_saved_estimate,
            .search_calls = self.search_calls,
            .read_calls = self.read_calls,
        };
    }

    /// Returns a caller-owned snapshot of all indexed entry summaries.
    /// Acquires `self.mutex` internally; safe to call concurrently with indexing
    /// or search. The caller must release the returned slice and its strings
    /// using `freeSummaries(allocator, items)`.
    pub fn listSummariesAlloc(self: *ContextStore, allocator: std.mem.Allocator) ![]EntrySummary {
        return self.cloneEntriesAlloc(EntrySummary, allocator, cloneSummaryEntry, freeSummaryFields);
    }

    /// Releases a slice previously returned by `listSummariesAlloc` using the
    /// same `allocator`.
    pub fn freeSummaries(allocator: std.mem.Allocator, items: []EntrySummary) void {
        for (items) |item| freeSummaryFields(allocator, item);
        allocator.free(items);
    }

    pub const SerializedEntry = struct {
        id: []u8,
        tool_name: []u8,
        hint: []u8,
        content: []u8,
        content_kind: structure_index.ContentKind = .plain,
        raw_bytes: usize,
        digest_bytes: usize,
        is_error: bool,
    };

    /// Returns a caller-owned deep copy of all indexed entries (including full
    /// raw content) for persistence across sessions. Acquires `self.mutex`
    /// internally; the caller must release the returned slice using
    /// `freeSerializedEntries(allocator, items)`.
    pub fn exportEntriesAlloc(self: *ContextStore, allocator: std.mem.Allocator) ![]SerializedEntry {
        return self.cloneEntriesAlloc(SerializedEntry, allocator, cloneSerializedEntry, freeSerializedFields);
    }

    /// Releases a slice previously returned by `exportEntriesAlloc` using the
    /// same `allocator`.
    pub fn freeSerializedEntries(allocator: std.mem.Allocator, items: []SerializedEntry) void {
        for (items) |item| freeSerializedFields(allocator, item);
        allocator.free(items);
    }

    fn cloneEntriesAlloc(
        self: *ContextStore,
        comptime T: type,
        allocator: std.mem.Allocator,
        comptime cloneOne: fn (std.mem.Allocator, Entry) std.mem.Allocator.Error!T,
        comptime freeOne: fn (std.mem.Allocator, T) void,
    ) ![]T {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var list = try allocator.alloc(T, self.entries.items.len);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |item| freeOne(allocator, item);
            allocator.free(list);
        }
        for (self.entries.items, 0..) |entry, i| {
            list[i] = try cloneOne(allocator, entry);
            filled += 1;
        }
        return list;
    }

    fn cloneSummaryEntry(allocator: std.mem.Allocator, entry: Entry) std.mem.Allocator.Error!EntrySummary {
        const id = try allocator.dupe(u8, entry.id);
        errdefer allocator.free(id);
        const tool_name = try allocator.dupe(u8, entry.tool_name);
        errdefer allocator.free(tool_name);
        const hint = try allocator.dupe(u8, entry.hint);
        errdefer allocator.free(hint);
        return .{
            .id = id,
            .tool_name = tool_name,
            .hint = hint,
            .raw_bytes = entry.raw_bytes,
            .digest_bytes = entry.digest_bytes,
            .line_count = entry.lineCount(),
            .is_error = entry.is_error,
        };
    }

    fn freeSummaryFields(allocator: std.mem.Allocator, item: EntrySummary) void {
        allocator.free(item.id);
        allocator.free(item.tool_name);
        allocator.free(item.hint);
    }

    fn cloneSerializedEntry(allocator: std.mem.Allocator, entry: Entry) std.mem.Allocator.Error!SerializedEntry {
        const id = try allocator.dupe(u8, entry.id);
        errdefer allocator.free(id);
        const tool_name = try allocator.dupe(u8, entry.tool_name);
        errdefer allocator.free(tool_name);
        const hint = try allocator.dupe(u8, entry.hint);
        errdefer allocator.free(hint);
        const content = try allocator.dupe(u8, entry.content);
        errdefer allocator.free(content);
        return .{
            .id = id,
            .tool_name = tool_name,
            .hint = hint,
            .content = content,
            .content_kind = entry.content_kind,
            .raw_bytes = entry.raw_bytes,
            .digest_bytes = entry.digest_bytes,
            .is_error = entry.is_error,
        };
    }

    fn freeSerializedFields(allocator: std.mem.Allocator, item: SerializedEntry) void {
        allocator.free(item.id);
        allocator.free(item.tool_name);
        allocator.free(item.hint);
        allocator.free(item.content);
    }

    /// Restores a previously exported entry (preserving its `ctx_N` ID and line
    /// index). Copies all input slices into `self.allocator` under `self.mutex`
    /// and advances `next_id` past `id` if numeric. Does not enforce FIFO caps.
    pub fn restoreEntry(
        self: *ContextStore,
        id: []const u8,
        tool_name: []const u8,
        hint: []const u8,
        content: []const u8,
        digest_bytes: usize,
        is_error: bool,
    ) !void {
        return self.restoreEntryWithKind(id, tool_name, hint, content, digest_bytes, is_error, null);
    }

    pub fn restoreEntryWithKind(
        self: *ContextStore,
        id: []const u8,
        tool_name: []const u8,
        hint: []const u8,
        content: []const u8,
        digest_bytes: usize,
        is_error: bool,
        content_kind_opt: ?structure_index.ContentKind,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.entries.items.len >= self.policy.max_entries or self.active_raw_bytes +| content.len > self.policy.max_total_bytes) {
            return error.ContextBudgetExceeded;
        }

        const id_dup = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_dup);
        const tn_dup = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(tn_dup);
        const hint_dup = try self.allocator.dupe(u8, hint);
        errdefer self.allocator.free(hint_dup);
        const content_dup = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(content_dup);
        const line_offsets = try buildLineOffsets(self.allocator, content_dup);
        errdefer self.allocator.free(line_offsets);
        const content_kind = content_kind_opt orelse structure_index.detectKind(tn_dup, hint_dup, content_dup);
        const sections = try structure_index.extractAlloc(self.allocator, content_kind, content_dup, line_offsets);
        errdefer structure_index.freeAll(self.allocator, sections);

        try self.entries.append(self.allocator, .{
            .id = id_dup,
            .tool_name = tn_dup,
            .hint = hint_dup,
            .content = content_dup,
            .line_offsets = line_offsets,
            .content_kind = content_kind,
            .sections = sections,
            .raw_bytes = content_dup.len,
            .digest_bytes = digest_bytes,
            .is_error = is_error,
        });
        self.active_raw_bytes += content_dup.len;
        self.indexed_count += 1;
        self.raw_bytes_total += content_dup.len;
        self.digest_bytes_total += digest_bytes;
        self.bytes_saved_total += content_dup.len -| digest_bytes;
        self.tokens_saved_estimate += (content_dup.len -| digest_bytes) * 2 / 7;

        if (std.mem.startsWith(u8, id, "ctx_")) {
            if (std.fmt.parseInt(u64, id["ctx_".len..], 10)) |num| {
                if (num >= self.next_id) self.next_id = num + 1;
            } else |_| {}
        }
    }

    pub fn isExcludedTool(tool_name: []const u8) bool {
        inline for (.{ "context_search", "context_read", "todo", "ask_user" }) |excluded| {
            if (std.mem.eql(u8, tool_name, excluded)) return true;
        }
        return false;
    }

    /// Indexes `text` if policy applies and returns a compact digest owned by
    /// `out_allocator`. Returns `null` when the output stays verbatim.
    /// Acquires `self.mutex` internally; stores deep copies in `self.allocator`
    /// and may evict older entries FIFO to stay within `policy` bounds.
    /// Does not retain references to `tool_name`, `hint`, or `text`.
    pub fn maybeIndexAlloc(
        self: *ContextStore,
        out_allocator: std.mem.Allocator,
        tool_name: []const u8,
        hint: []const u8,
        text: []const u8,
        is_error: bool,
    ) !?[]u8 {
        if (isExcludedTool(tool_name)) return null;
        if (text.len == 0) return null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const threshold = self.policy.effectiveThreshold() orelse return null;
        // Keep moderate errors verbatim so the model immediately sees full stack traces,
        // while still indexing genuinely huge error dumps (>= 2x threshold).
        const eff_threshold = if (is_error) threshold *| 2 else threshold;
        if (text.len < eff_threshold) return null;
        // Reject single entries larger than the store's aggregate budget (or max_entries == 0)
        // before evicting live entries, guaranteeing exported state stays importable.
        if (self.policy.max_entries == 0 or text.len > self.policy.max_total_bytes) return null;
        // Skip already-indexed digests.
        if (std.mem.startsWith(u8, text, "[Context Mode:")) return null;

        const id_num = self.next_id;
        const id_str = try self.allocator.print("ctx_{d}", .{id_num});
        errdefer self.allocator.free(id_str);

        const line_offsets = try buildLineOffsets(self.allocator, text);
        errdefer self.allocator.free(line_offsets);
        const content_kind = structure_index.detectKind(tool_name, hint, text);
        const sections = try structure_index.extractAlloc(self.allocator, content_kind, text, line_offsets);
        errdefer structure_index.freeAll(self.allocator, sections);

        const digest = try buildDigestAlloc(
            out_allocator,
            id_str,
            tool_name,
            hint,
            text,
            line_offsets,
            content_kind,
            sections,
            self.policy,
            is_error,
        );
        errdefer out_allocator.free(digest);
        if (digest.len + 256 >= text.len) {
            out_allocator.free(digest);
            structure_index.freeAll(self.allocator, sections);
            self.allocator.free(line_offsets);
            self.allocator.free(id_str);
            return null;
        }

        const owned_tool = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(owned_tool);
        const owned_hint = try clipHintAlloc(self.allocator, std.mem.trim(u8, hint, " \t\r\n"), 120);
        errdefer self.allocator.free(owned_hint);
        const owned_content = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_content);

        // Reserve slot capacity before FIFO eviction so allocation failure
        // cannot both evict live entries and fail to insert the new one.
        try self.entries.ensureUnusedCapacity(self.allocator, 1);

        // Enforce entry & memory caps via FIFO eviction.
        while (self.entries.items.len > 0 and
            (self.entries.items.len >= self.policy.max_entries or
                self.active_raw_bytes +| owned_content.len > self.policy.max_total_bytes))
        {
            var oldest = self.entries.orderedRemove(0);
            self.active_raw_bytes -|= oldest.raw_bytes;
            oldest.deinit(self.allocator);
        }

        self.entries.appendAssumeCapacity(.{
            .id = id_str,
            .tool_name = owned_tool,
            .hint = owned_hint,
            .content = owned_content,
            .line_offsets = line_offsets,
            .content_kind = content_kind,
            .sections = sections,
            .raw_bytes = text.len,
            .digest_bytes = digest.len,
            .is_error = is_error,
        });
        self.next_id += 1;
        self.active_raw_bytes += text.len;
        self.indexed_count += 1;
        self.raw_bytes_total +|= text.len;
        self.digest_bytes_total +|= digest.len;
        const saved_bytes = text.len -| digest.len;
        self.bytes_saved_total +|= saved_bytes;
        const raw_tok = context_budget.estimateTextTokens(text) catch (text.len / 4);
        const digest_tok = context_budget.estimateTextTokens(digest) catch (digest.len / 4);
        self.tokens_saved_estimate +|= raw_tok -| digest_tok;

        return digest;
    }

    pub const SearchOptions = struct {
        entry_id: ?[]const u8 = null,
        limit: usize = 5,
        context_lines: usize = 2,
        kind: ?structure_index.SectionKind = null,
        symbol: ?[]const u8 = null,
    };

    pub const ReadOptions = struct {
        entry_id: ?[]const u8 = null,
        start_line: usize = 1,
        limit: usize = 100,
        outline: bool = false,
        symbol: ?[]const u8 = null,
    };

    pub fn searchAlloc(
        self: *ContextStore,
        allocator: std.mem.Allocator,
        query: []const u8,
        entry_id: ?[]const u8,
        limit: usize,
        context_lines: usize,
    ) ![]u8 {
        return self.searchWithOptionsAlloc(allocator, query, .{
            .entry_id = entry_id,
            .limit = limit,
            .context_lines = context_lines,
        });
    }

    pub fn searchWithOptionsAlloc(
        self: *ContextStore,
        allocator: std.mem.Allocator,
        query: []const u8,
        opts: SearchOptions,
    ) ![]u8 {
        const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed_query.len == 0) return error.EmptyQuery;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_calls += 1;

        if (self.entries.items.len == 0) {
            return try allocator.dupe(u8, "No indexed outputs in Context Mode yet.");
        }

        const clamped_limit = @min(@max(opts.limit, 1), 20);
        const clamped_ctx = @min(opts.context_lines, 10);

        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const query_terms = try structure_index.splitIdentifierTermsAlloc(scratch, trimmed_query);
        const query_lower = try lowerAsciiAlloc(scratch, trimmed_query);
        const symbol_lower: ?[]const u8 = if (opts.symbol) |sym| blk: {
            const st = std.mem.trim(u8, sym, " \t\r\n");
            break :blk if (st.len > 0) try lowerAsciiAlloc(scratch, st) else null;
        } else null;

        const ChunkRef = struct {
            entry_idx: usize,
            start_line: usize, // 0-indexed
            end_line: usize, // exclusive
            text: []const u8,
            term_count: usize,
            section_kind: ?structure_index.SectionKind = null,
            section_name: ?[]const u8 = null,
            section_span: usize = std.math.maxInt(usize),
            is_first_chunk: bool = false,
            byte_start: ?usize = null,
            byte_end: ?usize = null,
        };

        var chunks: std.ArrayList(ChunkRef) = .empty;
        const fallback_chunk_lines: usize = 16;
        const max_section_chunk_lines: usize = 48;
        const split_section_lines: usize = 32;
        var matched_entry_found = false;

        for (self.entries.items, 0..) |*entry, ei| {
            if (opts.entry_id) |want_id| {
                if (!std.mem.eql(u8, entry.id, want_id)) continue;
                matched_entry_found = true;
            }
            const total_lines = entry.lineCount();
            if (total_lines == 0) continue;

            if (entry.sections.len > 0) {
                const unfiltered = opts.kind == null and symbol_lower == null;
                const covered = if (unfiltered)
                    try scratch.alloc(bool, total_lines)
                else
                    null;
                if (covered) |cov| @memset(cov, false);
                var covered_bytes: std.ArrayList(Entry.ByteRange) = .empty;
                var has_byte_bounded = false;

                for (entry.sections) |sec| {
                    if (opts.kind) |want_kind| {
                        if (!sec.kind.matchesFilter(want_kind)) continue;
                    }
                    if (symbol_lower) |want_sym| {
                        if (!containsIgnoreCaseAscii(sec.name, want_sym)) continue;
                    }
                    const s_start = @min(sec.start_line, total_lines);
                    const s_end = @min(@max(sec.end_line, s_start + 1), total_lines);
                    if (s_start >= s_end) continue;
                    const span = s_end - s_start;
                    const step = if (span > max_section_chunk_lines) split_section_lines else span;

                    if (sec.byte_start != null and sec.byte_end != null) {
                        const sec_b_start = @min(sec.byte_start.?, entry.content.len);
                        const sec_b_end = @min(@max(sec.byte_end.?, sec_b_start), entry.content.len);
                        if (unfiltered) {
                            has_byte_bounded = true;
                            if (sec_b_start < sec_b_end) {
                                try covered_bytes.append(scratch, .{ .start = sec_b_start, .end = sec_b_end });
                            }
                        }
                        var cur = s_start;
                        while (cur < s_end) : (cur += step) {
                            const c_end = @min(s_end, cur + step);
                            const line_b_start = entry.line_offsets[cur];
                            const line_b_end = if (c_end < total_lines) entry.line_offsets[c_end] else entry.content.len;
                            const c_b_start = @max(line_b_start, sec_b_start);
                            const c_b_end = @min(line_b_end, sec_b_end);
                            if (c_b_start >= c_b_end) continue;
                            const slice = entry.content[c_b_start..c_b_end];
                            try chunks.append(scratch, .{
                                .entry_idx = ei,
                                .start_line = cur,
                                .end_line = c_end,
                                .text = slice,
                                .term_count = countTermsFast(slice),
                                .section_kind = sec.kind,
                                .section_name = sec.name,
                                .section_span = span,
                                .is_first_chunk = cur == s_start,
                                .byte_start = c_b_start,
                                .byte_end = c_b_end,
                            });
                        }
                    } else {
                        if (covered) |cov| {
                            for (s_start..s_end) |li| cov[li] = true;
                            const sb = entry.line_offsets[s_start];
                            const eb = if (s_end < total_lines) entry.line_offsets[s_end] else entry.content.len;
                            if (sb < eb) try covered_bytes.append(scratch, .{ .start = sb, .end = eb });
                        }
                        var cur = s_start;
                        while (cur < s_end) : (cur += step) {
                            const c_end = @min(s_end, cur + step);
                            const byte_start = entry.line_offsets[cur];
                            const byte_end = if (c_end < total_lines) entry.line_offsets[c_end] else entry.content.len;
                            const slice = entry.content[byte_start..byte_end];
                            try chunks.append(scratch, .{
                                .entry_idx = ei,
                                .start_line = cur,
                                .end_line = c_end,
                                .text = slice,
                                .term_count = countTermsFast(slice),
                                .section_kind = sec.kind,
                                .section_name = sec.name,
                                .section_span = span,
                                .is_first_chunk = cur == s_start,
                            });
                        }
                    }
                }

                // Cover uncovered gaps when no structural filter is active.
                if (covered) |cov| {
                    if (has_byte_bounded) {
                        @import("sort").slice(Entry.ByteRange, covered_bytes.items, struct {
                            fn less(lhs: Entry.ByteRange, rhs: Entry.ByteRange) bool {
                                if (lhs.start != rhs.start) return lhs.start < rhs.start;
                                return lhs.end < rhs.end;
                            }
                        }.less);
                        var cursor: usize = 0;
                        var ri: usize = 0;
                        while (cursor < entry.content.len) {
                            var gap_end = entry.content.len;
                            while (ri < covered_bytes.items.len and covered_bytes.items[ri].end <= cursor) : (ri += 1) {}
                            if (ri < covered_bytes.items.len) {
                                if (covered_bytes.items[ri].start <= cursor) {
                                    cursor = covered_bytes.items[ri].end;
                                    continue;
                                }
                                gap_end = covered_bytes.items[ri].start;
                            }
                            if (gap_end > cursor) {
                                const gap_slice = entry.content[cursor..gap_end];
                                if (countTermsFast(gap_slice) > 0) {
                                    const max_gap_chunk: usize = 4096;
                                    const overlap_bytes: usize = 256;
                                    var w_start = cursor;
                                    while (w_start < gap_end) {
                                        var w_end = @min(gap_end, w_start + max_gap_chunk);
                                        if (w_end < gap_end) {
                                            // Back off UTF-8 continuation bytes and prefer comma/newline delimiter.
                                            while (w_end > w_start and (entry.content[w_end] & 0xc0) == 0x80) w_end -= 1;
                                            var split_pos = w_end;
                                            const min_split = w_start + (w_end - w_start) / 2;
                                            while (split_pos > min_split) : (split_pos -= 1) {
                                                const ch = entry.content[split_pos - 1];
                                                if (ch == ',' or ch == '\n' or ch == ' ') {
                                                    w_end = split_pos;
                                                    break;
                                                }
                                            }
                                            if (w_end <= w_start) w_end = @min(gap_end, w_start + max_gap_chunk);
                                        }
                                        const w_slice = entry.content[w_start..w_end];
                                        const sl = lineIndexForByte(entry.line_offsets, w_start);
                                        const el = @min(total_lines, lineIndexForByte(entry.line_offsets, w_end - 1) + 1);
                                        try chunks.append(scratch, .{
                                            .entry_idx = ei,
                                            .start_line = sl,
                                            .end_line = el,
                                            .text = w_slice,
                                            .term_count = countTermsFast(w_slice),
                                            .byte_start = w_start,
                                            .byte_end = w_end,
                                        });
                                        if (w_end >= gap_end) break;
                                        var next_start = w_end -| overlap_bytes;
                                        while (next_start < w_end and (entry.content[next_start] & 0xc0) == 0x80) next_start += 1;
                                        if (next_start <= w_start) next_start = w_end;
                                        w_start = next_start;
                                    }
                                }
                            }
                            cursor = gap_end;
                        }
                    } else {
                        var li: usize = 0;
                        while (li < total_lines) {
                            if (cov[li]) {
                                li += 1;
                                continue;
                            }
                            const gap_start = li;
                            while (li < total_lines and !cov[li] and li - gap_start < fallback_chunk_lines) : (li += 1) {}
                            const byte_start = entry.line_offsets[gap_start];
                            const byte_end = if (li < total_lines) entry.line_offsets[li] else entry.content.len;
                            const slice = entry.content[byte_start..byte_end];
                            try chunks.append(scratch, .{
                                .entry_idx = ei,
                                .start_line = gap_start,
                                .end_line = li,
                                .text = slice,
                                .term_count = countTermsFast(slice),
                            });
                        }
                    }
                }
            } else if (opts.kind == null and symbol_lower == null) {
                var start: usize = 0;
                while (start < total_lines) : (start += fallback_chunk_lines) {
                    const end = @min(total_lines, start + fallback_chunk_lines);
                    const byte_start = entry.line_offsets[start];
                    const byte_end = if (end < total_lines) entry.line_offsets[end] else entry.content.len;
                    const slice = entry.content[byte_start..byte_end];
                    try chunks.append(scratch, .{
                        .entry_idx = ei,
                        .start_line = start,
                        .end_line = end,
                        .text = slice,
                        .term_count = countTermsFast(slice),
                    });
                }
            }
        }

        if (opts.entry_id != null and !matched_entry_found) {
            return try allocator.print("Indexed entry '{s}' not found. Call context_read without an id to list available entries.", .{opts.entry_id.?});
        }
        if (chunks.items.len == 0) {
            return try allocator.dupe(u8, "No matching structural sections or searchable content found.");
        }

        // Compute document frequency per query term and average chunk length for BM25.
        var total_terms: f64 = 0;
        for (chunks.items) |c| total_terms += @floatFromInt(@max(@as(usize, 1), c.term_count));
        const avg_dl = total_terms / @as(f64, @floatFromInt(chunks.items.len));
        const n_docs: f64 = @floatFromInt(chunks.items.len);

        const df = try scratch.alloc(usize, query_terms.len);
        @memset(df, 0);
        for (chunks.items) |c| {
            for (query_terms, 0..) |qt, ti| {
                const text_hit = containsIgnoreCaseAscii(c.text, qt);
                const sym_hit = c.is_first_chunk and c.section_name != null and containsIgnoreCaseAscii(c.section_name.?, qt);
                if (text_hit or sym_hit) {
                    df[ti] += 1;
                }
            }
        }

        const Scored = struct {
            chunk_idx: usize,
            score: f64,
            section_span: usize,
        };
        var scored: std.ArrayList(Scored) = .empty;
        const k1: f64 = 1.2;
        const b: f64 = 0.75;

        for (chunks.items, 0..) |c, ci| {
            var score: f64 = 0;
            var body_matched = false;
            const dl: f64 = @floatFromInt(@max(@as(usize, 1), c.term_count));
            for (query_terms, 0..) |qt, ti| {
                const tf_u = countOccurrencesIgnoreCaseAscii(c.text, qt);
                if (tf_u > 0) {
                    body_matched = true;
                    const df_f: f64 = @floatFromInt(df[ti]);
                    const idf = @log((n_docs - df_f + 0.5) / (df_f + 0.5) + 1.0);
                    const tf: f64 = @floatFromInt(tf_u);
                    score += idf * ((tf * (k1 + 1.0)) / (tf + k1 * (1.0 - b + b * dl / avg_dl)));
                }
            }
            // Exact phrase / CJK / symbol substring boost in chunk body.
            if (containsIgnoreCaseAscii(c.text, query_lower)) {
                body_matched = true;
                score += 4.0;
            }
            // Apply symbol-name boosts ONLY to the section's header chunk or chunks
            // that actually matched query text, avoiding padding-chunk false positives.
            if (c.section_name) |sec_name| {
                if (c.is_first_chunk or body_matched) {
                    for (query_terms) |qt| {
                        if (containsIgnoreCaseAscii(sec_name, qt)) score += 2.0;
                    }
                    if (eqlIgnoreCaseAscii(sec_name, query_lower)) {
                        score += 8.0;
                    } else if (containsIgnoreCaseAscii(sec_name, query_lower)) {
                        score += 3.5;
                    }
                }
            }
            if (score > 0) {
                // Slight specificity bonus so nested sections (e.g. fn Parent.foo)
                // outrank enclosing sections (type Parent) on identical body lines.
                if (c.section_name != null and c.section_span > 0 and c.section_span < std.math.maxInt(usize)) {
                    score += 0.25 / (1.0 + @as(f64, @floatFromInt(c.section_span)) / 32.0);
                }
                try scored.append(scratch, .{
                    .chunk_idx = ci,
                    .score = score,
                    .section_span = c.section_span,
                });
            }
        }

        if (scored.items.len == 0) {
            return try allocator.print(
                "No matches for \"{s}\" across {d} indexed entry(s). Try broader terms or call context_read to browse lines.",
                .{ trimmed_query, if (opts.entry_id != null) @as(usize, 1) else self.entries.items.len },
            );
        }

        @import("sort").slice(Scored, scored.items, struct {
            fn greater(lhs: Scored, rhs: Scored) bool {
                if (@abs(lhs.score - rhs.score) > 1e-6) return lhs.score > rhs.score;
                if (lhs.section_span != rhs.section_span) return lhs.section_span < rhs.section_span;
                return lhs.chunk_idx < rhs.chunk_idx;
            }
        }.greater);

        // Deduplicate individual matched source ranges per entry (BEFORE context-line
        // expansion), preserving distinct unmatched occurrences inside enclosing sections
        // (e.g. a class field match outside an already-selected inner method) and isolating
        // byte-bounded JSON keys across both single-line and multiline sections.
        const SelectedHit = struct {
            chunk_idx: usize,
            score: f64,
            entry_idx: usize,
            match_byte_start: usize,
            match_byte_end: usize,
            win_start: usize,
            win_end: usize,
        };
        var selected: std.ArrayList(SelectedHit) = .empty;
        const max_scan = @min(scored.items.len, @as(usize, clamped_limit) * 8);
        for (scored.items[0..max_scan]) |hit| {
            if (selected.items.len >= clamped_limit) break;
            const c = chunks.items[hit.chunk_idx];
            const entry = &self.entries.items[c.entry_idx];
            const is_byte_bounded = c.byte_start != null and c.byte_end != null;

            var emitted_any = false;
            var any_body_match_in_chunk = false;

            // Single-line byte-bounded chunks (e.g. minified JSON keys or >512 overlapping
            // fallback windows): deduplicate by tight match byte span so overlapping window
            // borders never drop distinct distant matches or duplicate the same match.
            if (is_byte_bounded and c.start_line + 1 == c.end_line) {
                const b0 = entry.lineSliceBounds(c.start_line, c.byte_start, c.byte_end);
                const slice_full = entry.content[b0.start..b0.end];
                var search_from: usize = 0;
                while (search_from < slice_full.len and selected.items.len < clamped_limit) {
                    const hit_span = findFirstQueryMatch(slice_full[search_from..], query_lower, query_terms) orelse break;
                    any_body_match_in_chunk = true;
                    const abs_start = b0.start + search_from + hit_span.start;
                    const abs_end = @max(abs_start + hit_span.len, abs_start + 1);
                    var cov_span = false;
                    for (selected.items) |prev| {
                        if (prev.entry_idx == c.entry_idx and abs_start < prev.match_byte_end and prev.match_byte_start < abs_end) {
                            cov_span = true;
                            break;
                        }
                    }
                    if (!cov_span) {
                        try selected.append(scratch, .{
                            .chunk_idx = hit.chunk_idx,
                            .score = hit.score,
                            .entry_idx = c.entry_idx,
                            .match_byte_start = abs_start,
                            .match_byte_end = abs_end,
                            .win_start = c.start_line,
                            .win_end = c.end_line,
                        });
                        emitted_any = true;
                        break;
                    }
                    search_from += hit_span.start + @max(hit_span.len, 1);
                }
            } else {
                var li = c.start_line;
                while (li < c.end_line and selected.items.len < clamped_limit) {
                    // Skip lines whose byte range in this chunk is already covered by a higher-ranked hit.
                    const cur_bounds = entry.lineSliceBounds(li, c.byte_start, c.byte_end);
                    const cur_hi = @max(cur_bounds.end, cur_bounds.start + 1);
                    var line_cov = false;
                    for (selected.items) |prev| {
                        if (prev.entry_idx == c.entry_idx and cur_bounds.start < prev.match_byte_end and prev.match_byte_start < cur_hi) {
                            line_cov = true;
                            break;
                        }
                    }
                    if (line_cov) {
                        const line = entry.lineSliceWithinBounds(li, c.byte_start, c.byte_end);
                        if (lineMatchesQuery(line, query_lower, query_terms)) any_body_match_in_chunk = true;
                        li += 1;
                        continue;
                    }

                    // Scan a maximal contiguous uncovered run inside this chunk, splitting
                    // distant matching lines separated by more than `2 * clamped_ctx`
                    // non-matching lines into separate focused match clusters.
                    const run_start = li;
                    var run_end = li;
                    while (run_end < c.end_line) : (run_end += 1) {
                        const lb = entry.lineSliceBounds(run_end, c.byte_start, c.byte_end);
                        const lhi = @max(lb.end, lb.start + 1);
                        var cov_now = false;
                        for (selected.items) |prev| {
                            if (prev.entry_idx == c.entry_idx and lb.start < prev.match_byte_end and prev.match_byte_start < lhi) {
                                cov_now = true;
                                break;
                            }
                        }
                        if (cov_now) break;
                    }
                    li = run_end;

                    const max_merge_gap = @as(usize, clamped_ctx) * 2;
                    var scan = run_start;
                    while (scan < run_end and selected.items.len < clamped_limit) {
                        const line_s = entry.lineSliceWithinBounds(scan, c.byte_start, c.byte_end);
                        if (!lineMatchesQuery(line_s, query_lower, query_terms)) {
                            scan += 1;
                            continue;
                        }
                        any_body_match_in_chunk = true;
                        const fm = scan;
                        var last_m = scan;
                        scan += 1;
                        while (scan < run_end) : (scan += 1) {
                            if (scan - last_m - 1 > max_merge_gap) break;
                            const next_line = entry.lineSliceWithinBounds(scan, c.byte_start, c.byte_end);
                            if (lineMatchesQuery(next_line, query_lower, query_terms)) {
                                last_m = scan;
                            }
                        }
                        const b0 = entry.lineSliceBounds(fm, c.byte_start, c.byte_end);
                        const b1 = entry.lineSliceBounds(last_m, c.byte_start, c.byte_end);
                        const m_b_start = b0.start;
                        const m_b_end = @max(b1.end, m_b_start + 1);
                        const win_start = if (is_byte_bounded)
                            @max(c.start_line, fm -| clamped_ctx)
                        else if (run_start > c.start_line)
                            @max(run_start, fm -| clamped_ctx)
                        else
                            fm -| clamped_ctx;
                        const win_end = if (is_byte_bounded)
                            @min(c.end_line, last_m +| 1 +| clamped_ctx)
                        else if (run_end < c.end_line)
                            @min(run_end, last_m +| 1 +| clamped_ctx)
                        else
                            @min(entry.lineCount(), last_m +| 1 +| clamped_ctx);
                        try selected.append(scratch, .{
                            .chunk_idx = hit.chunk_idx,
                            .score = hit.score,
                            .entry_idx = c.entry_idx,
                            .match_byte_start = m_b_start,
                            .match_byte_end = m_b_end,
                            .win_start = win_start,
                            .win_end = win_end,
                        });
                        emitted_any = true;
                    }
                }
            }

            // Pure symbol-name match (no body line matched): emit header if uncovered.
            if (!emitted_any and !any_body_match_in_chunk and selected.items.len < clamped_limit and c.start_line < c.end_line) {
                const b0 = entry.lineSliceBounds(c.start_line, c.byte_start, c.byte_end);
                const b0_hi = @max(b0.end, b0.start + 1);
                var hdr_cov = false;
                for (selected.items) |prev| {
                    if (prev.entry_idx == c.entry_idx and b0.start < prev.match_byte_end and prev.match_byte_start < b0_hi) {
                        hdr_cov = true;
                        break;
                    }
                }
                if (!hdr_cov) {
                    const win_end = if (is_byte_bounded)
                        @min(c.end_line, c.start_line +| 1 +| clamped_ctx)
                    else
                        @min(entry.lineCount(), c.start_line +| 1 +| clamped_ctx);
                    try selected.append(scratch, .{
                        .chunk_idx = hit.chunk_idx,
                        .score = hit.score,
                        .entry_idx = c.entry_idx,
                        .match_byte_start = b0.start,
                        .match_byte_end = b0_hi,
                        .win_start = c.start_line,
                        .win_end = win_end,
                    });
                }
            }
        }

        const max_out_bytes: usize = 16 * 1024;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const take = selected.items.len;
        try out.print(allocator, "Found {d} matching snippet(s) for \"{s}\" (showing top {d}):\n", .{ take, trimmed_query, take });

        for (selected.items[0..take], 0..) |hit, rank| {
            const c = chunks.items[hit.chunk_idx];
            const entry = &self.entries.items[c.entry_idx];
            const win_start = hit.win_start;
            const win_end = hit.win_end;

            if (c.section_name) |sec_name| {
                const sec_lbl = if (c.section_kind) |sk| sk.label() else "section";
                if (entry.content_kind != .plain) {
                    try out.print(
                        allocator,
                        "\n--- [{d}] {s} ({s} · {s}) lines {d}-{d} in {s} {s} (score {d:.2}) ---\n",
                        .{ rank + 1, entry.id, entry.tool_name, entry.content_kind.label(), win_start + 1, win_end, sec_lbl, sec_name, hit.score },
                    );
                } else {
                    try out.print(
                        allocator,
                        "\n--- [{d}] {s} ({s}) lines {d}-{d} in {s} {s} (score {d:.2}) ---\n",
                        .{ rank + 1, entry.id, entry.tool_name, win_start + 1, win_end, sec_lbl, sec_name, hit.score },
                    );
                }
            } else {
                try out.print(
                    allocator,
                    "\n--- [{d}] {s} ({s}) lines {d}-{d} (score {d:.2}) ---\n",
                    .{ rank + 1, entry.id, entry.tool_name, win_start + 1, win_end, hit.score },
                );
            }
            var cur = win_start;
            while (cur < win_end) : (cur += 1) {
                if (out.items.len >= max_out_bytes) {
                    try out.appendSlice(allocator, "\n[...search output truncated at 16 KiB; use context_read for exact lines]\n");
                    return try out.toOwnedSlice(allocator);
                }
                const raw_line = entry.lineSliceWithinBounds(cur, c.byte_start, c.byte_end);
                const display = if (c.byte_start != null and c.byte_end != null and win_start + 1 == win_end)
                    std.mem.trim(u8, raw_line, " \t\r\n")
                else
                    raw_line;
                const clipped = clipAroundMatch(display, query_lower, query_terms, 400);
                try out.print(allocator, "{d}: {s}{s}{s}\n", .{
                    cur + 1,
                    if (clipped.lead_ellipsis) "..." else "",
                    clipped.slice,
                    if (clipped.trail_ellipsis) "..." else "",
                });
            }
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn readAlloc(
        self: *ContextStore,
        allocator: std.mem.Allocator,
        entry_id: ?[]const u8,
        start_line: usize,
        limit: usize,
    ) ![]u8 {
        return self.readWithOptionsAlloc(allocator, .{
            .entry_id = entry_id,
            .start_line = start_line,
            .limit = limit,
        });
    }

    pub fn readWithOptionsAlloc(
        self: *ContextStore,
        allocator: std.mem.Allocator,
        opts: ReadOptions,
    ) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.read_calls += 1;

        const want_id = if (opts.entry_id) |id| std.mem.trim(u8, id, " \t\r\n") else "";
        if (want_id.len == 0) {
            if (self.entries.items.len == 0) {
                return try allocator.dupe(u8, "No indexed outputs in Context Mode yet.");
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.print(
                allocator,
                "Indexed Context Mode entries ({d} active, ~{d} tokens saved total):\n",
                .{ self.entries.items.len, self.tokens_saved_estimate },
            );
            for (self.entries.items) |entry| {
                try out.print(
                    allocator,
                    "- {s} [{s}{s}] {d} lines, {d}B -> {d}B digest",
                    .{ entry.id, entry.tool_name, if (entry.is_error) " ERR" else "", entry.lineCount(), entry.raw_bytes, entry.digest_bytes },
                );
                if (entry.content_kind != .plain or entry.sections.len > 0) {
                    try out.print(allocator, " · {s} ({d} sections)", .{ entry.content_kind.label(), entry.sections.len });
                }
                if (entry.hint.len > 0) {
                    try out.print(allocator, " ({s})", .{entry.hint});
                }
                try out.append(allocator, '\n');
            }
            return try out.toOwnedSlice(allocator);
        }

        const entry = for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, want_id)) break e;
        } else {
            return try allocator.print("Indexed entry '{s}' not found. Call context_read without id to list available entries.", .{want_id});
        };

        if (opts.outline) {
            const start_sec: usize = if (opts.start_line > 0) opts.start_line - 1 else 0;
            const max_items = @min(@max(opts.limit, 1), 500);
            return structure_index.formatOutlineAlloc(
                allocator,
                entry.id,
                entry.tool_name,
                entry.content_kind,
                entry.lineCount(),
                entry.sections,
                start_sec,
                max_items,
                16 * 1024,
            );
        }

        const total = entry.lineCount();
        if (total == 0) {
            return try allocator.print("{s} ({s}) is empty.", .{ entry.id, entry.tool_name });
        }

        const clamped_limit = @min(@max(opts.limit, 1), 500);
        var first_idx: usize = if (opts.start_line > 0) opts.start_line - 1 else 0;
        var end_idx: usize = 0;
        var matched_sec: ?*const structure_index.Section = null;

        if (opts.symbol) |raw_sym| {
            const sym = std.mem.trim(u8, raw_sym, " \t\r\n");
            if (sym.len > 0) {
                var sym_lower_buf: [128]u8 = undefined;
                const sym_len = @min(sym.len, sym_lower_buf.len);
                for (sym[0..sym_len], sym_lower_buf[0..sym_len]) |c, *dst| dst.* = std.ascii.toLower(c);
                const sym_lower = sym_lower_buf[0..sym_len];

                var partial: ?*const structure_index.Section = null;
                for (entry.sections) |*sec| {
                    if (eqlIgnoreCaseAscii(sec.name, sym_lower)) {
                        matched_sec = sec;
                        break;
                    }
                    if (partial == null and containsIgnoreCaseAscii(sec.name, sym_lower)) {
                        partial = sec;
                    }
                }
                if (matched_sec == null) matched_sec = partial;
                const found = matched_sec orelse {
                    return try allocator.print(
                        "Symbol/section '{s}' not found in {s}. Call context_read(id=\"{s}\", outline=true) to inspect available sections.",
                        .{ sym, entry.id, entry.id },
                    );
                };
                first_idx = @min(found.start_line, total - 1);
                const sec_end = @min(@max(found.end_line, first_idx +| 1), total);
                end_idx = @min(sec_end, first_idx +| clamped_limit);
            }
        }

        if (matched_sec == null) {
            if (first_idx >= total) {
                return try allocator.print("{s} has {d} lines; startLine {d} is past end.", .{ entry.id, total, opts.start_line });
            }
            end_idx = @min(total, first_idx +| clamped_limit);
        }

        const max_out_bytes: usize = 16 * 1024;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (matched_sec) |sec| {
            try out.print(
                allocator,
                "{s} ({s} · {s}) {s} {s} lines {d}-{d} of {d}:\n",
                .{ entry.id, entry.tool_name, entry.content_kind.label(), sec.kind.label(), sec.name, first_idx + 1, end_idx, total },
            );
        } else {
            try out.print(
                allocator,
                "{s} ({s}) lines {d}-{d} of {d}:\n",
                .{ entry.id, entry.tool_name, first_idx + 1, end_idx, total },
            );
        }
        const footer_reserve: usize = 128;
        var idx = first_idx;
        var truncated_bytes = false;
        while (idx < end_idx) : (idx += 1) {
            const raw_line = if (matched_sec) |sec|
                entry.lineSliceWithinBounds(idx, sec.byte_start, sec.byte_end)
            else
                entry.lineText(idx);
            const line = if (matched_sec != null and matched_sec.?.byte_start != null and first_idx + 1 == end_idx)
                std.mem.trim(u8, raw_line, " \t\r\n")
            else
                raw_line;
            const budget = max_out_bytes -| out.items.len -| footer_reserve;
            if (line.len + 16 > budget) {
                if (idx == first_idx) {
                    const take_bytes = budget -| 16;
                    const clipped = clipUtf8(line, take_bytes);
                    try out.print(allocator, "{d}: {s}\n", .{ idx + 1, clipped });
                    idx += 1;
                }
                truncated_bytes = true;
                break;
            }
            try out.print(allocator, "{d}: {s}\n", .{ idx + 1, line });
        }
        if (truncated_bytes or idx < total) {
            try out.print(
                allocator,
                "[Showing through line {d} of {d}. Pass startLine={d} to continue.]\n",
                .{ idx, total, idx + 1 },
            );
        }
        return try out.toOwnedSlice(allocator);
    }
};

fn lineIndexForByte(line_offsets: []const usize, pos: usize) usize {
    if (line_offsets.len == 0) return 0;
    var lo: usize = 0;
    var hi: usize = line_offsets.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (line_offsets[mid] <= pos) {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return lo;
}

fn lineMatchesQuery(line: []const u8, query_lower: []const u8, query_terms: []const []const u8) bool {
    return findFirstQueryMatch(line, query_lower, query_terms) != null;
}

const MatchSpan = struct {
    start: usize,
    len: usize,
};

fn indexOfIgnoreCaseAscii(haystack: []const u8, needle_lower: []const u8) ?usize {
    if (needle_lower.len == 0 or haystack.len < needle_lower.len) return null;
    const last = haystack.len - needle_lower.len;
    var i: usize = 0;
    while (i <= last) : (i += 1) {
        var j: usize = 0;
        while (j < needle_lower.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) break;
        }
        if (j == needle_lower.len) return i;
    }
    return null;
}

fn findFirstQueryMatch(line: []const u8, query_lower: []const u8, query_terms: []const []const u8) ?MatchSpan {
    if (indexOfIgnoreCaseAscii(line, query_lower)) |pos| {
        return .{ .start = pos, .len = query_lower.len };
    }
    var best: ?MatchSpan = null;
    for (query_terms) |qt| {
        if (indexOfIgnoreCaseAscii(line, qt)) |pos| {
            if (best == null or pos < best.?.start) {
                best = .{ .start = pos, .len = qt.len };
            }
        }
    }
    return best;
}

const ClippedSnippet = struct {
    slice: []const u8,
    lead_ellipsis: bool = false,
    trail_ellipsis: bool = false,
};

fn clipAroundMatch(line: []const u8, query_lower: []const u8, query_terms: []const []const u8, max_bytes: usize) ClippedSnippet {
    if (line.len <= max_bytes) return .{ .slice = line };
    const match_opt = findFirstQueryMatch(line, query_lower, query_terms);
    if (match_opt == null or match_opt.?.start < max_bytes / 2) {
        return .{ .slice = clipUtf8(line, max_bytes), .trail_ellipsis = true };
    }
    var start = match_opt.?.start -| (max_bytes / 3);
    while (start < line.len and (line[start] & 0xc0) == 0x80) start += 1;
    const sub = clipUtf8(line[start..], max_bytes);
    return .{
        .slice = sub,
        .lead_ellipsis = start > 0,
        .trail_ellipsis = start + sub.len < line.len,
    };
}

fn buildLineOffsets(allocator: std.mem.Allocator, text: []const u8) ![]usize {
    var offsets: std.ArrayList(usize) = .empty;
    errdefer offsets.deinit(allocator);
    if (text.len == 0) return offsets.toOwnedSlice(allocator);
    try offsets.append(allocator, 0);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n' and i + 1 < text.len) {
            try offsets.append(allocator, i + 1);
        }
    }
    return offsets.toOwnedSlice(allocator);
}

fn buildDigestAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    tool_name: []const u8,
    hint: []const u8,
    text: []const u8,
    line_offsets: []const usize,
    content_kind: structure_index.ContentKind,
    sections: []const structure_index.Section,
    policy: Policy,
    is_error: bool,
) ![]u8 {
    const total_lines = line_offsets.len;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const est_raw_tok = context_budget.estimateTextTokens(text) catch (text.len / 4);
    try out.print(
        allocator,
        "[Context Mode: indexed {s}{s} output as {s} ({d} bytes, {d} lines, ~{d} tok)",
        .{ tool_name, if (is_error) " error" else "", id, text.len, total_lines, est_raw_tok },
    );
    if (content_kind != .plain) {
        try out.print(allocator, " · {s}", .{content_kind.label()});
    }
    const trimmed_hint = clipUtf8(std.mem.trim(u8, hint, " \t\r\n"), 80);
    if (trimmed_hint.len > 0) {
        try out.print(allocator, " · {s}", .{trimmed_hint});
    }
    try out.appendSlice(allocator, "]\n");

    if (sections.len > 0) {
        const outline_cap_bytes: usize = 700;
        const start_len = out.items.len;
        try out.print(allocator, "Structure outline ({d} section(s)):\n", .{sections.len});
        const max_preview = @min(sections.len, 10);
        var shown: usize = 0;
        for (sections[0..max_preview]) |sec| {
            const end_1 = @max(sec.start_line + 1, sec.end_line);
            if (out.items.len - start_len + sec.name.len + 32 > outline_cap_bytes and shown > 0) break;
            try out.print(allocator, "  {s} {s} (L{d}-L{d})\n", .{ sec.kind.label(), sec.name, sec.start_line + 1, end_1 });
            shown += 1;
        }
        if (sections.len > shown) {
            try out.print(allocator, "  ... (+{d} more; call context_read(id=\"{s}\", outline=true))\n", .{ sections.len - shown, id });
        }
    }

    // Extract up to 5 notable diagnostic/error lines across the full output.
    var signals: [5]struct { line_no: usize, slice: []const u8 } = undefined;
    var sig_count: usize = 0;
    for (line_offsets, 0..) |start, idx| {
        if (sig_count >= signals.len) break;
        var end = if (idx + 1 < line_offsets.len) line_offsets[idx + 1] else text.len;
        if (end > start and text[end - 1] == '\n') end -= 1;
        if (end > start and text[end - 1] == '\r') end -= 1;
        const line = std.mem.trim(u8, text[start..end], " \t");
        if (line.len == 0) continue;
        if (isSignalLine(line)) {
            signals[sig_count] = .{ .line_no = idx + 1, .slice = clipUtf8(line, 160) };
            sig_count += 1;
        }
    }
    if (sig_count > 0) {
        try out.appendSlice(allocator, "Key signals:\n");
        for (signals[0..sig_count]) |sig| {
            try out.print(allocator, "  L{d}: {s}\n", .{ sig.line_no, sig.slice });
        }
    }

    const head = clipUtf8(text, policy.preview_head_bytes);
    try out.appendSlice(allocator, "Head preview:\n");
    try out.appendSlice(allocator, head);
    if (head.len > 0 and head[head.len - 1] != '\n') try out.append(allocator, '\n');

    if (text.len > head.len + 64 and policy.preview_tail_bytes > 0) {
        const tail = clipUtf8Tail(text[head.len..], policy.preview_tail_bytes);
        if (tail.len > 0) {
            try out.print(allocator, "... ({d} bytes omitted) ...\nTail preview:\n", .{text.len - head.len - tail.len});
            try out.appendSlice(allocator, tail);
            if (tail[tail.len - 1] != '\n') try out.append(allocator, '\n');
        }
    }

    if (sections.len > 0) {
        try out.print(
            allocator,
            "Retrieve details with context_search(id=\"{s}\", query=\"...\") or context_read(id=\"{s}\", symbol=\"...\"|outline=true|startLine=1).\n",
            .{ id, id },
        );
    } else {
        try out.print(
            allocator,
            "Retrieve details with context_search(id=\"{s}\", query=\"...\") or context_read(id=\"{s}\", startLine=1, limit=100).\n",
            .{ id, id },
        );
    }
    return try out.toOwnedSlice(allocator);
}

fn isSignalLine(line: []const u8) bool {
    inline for (.{ "error:", "fatal:", "panic:", "traceback", "exception:", "failed:", "fail ", "assertion", "denied", "segmentation fault" }) |kw| {
        if (containsIgnoreCaseAscii(line, kw)) return true;
    }
    return false;
}

fn clipUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var n = max_bytes;
    while (n > 0 and (text[n] & 0xc0) == 0x80) : (n -= 1) {}
    return text[0..n];
}

/// Clip display hints to `max_bytes`; for long path-like hints, keep the tail
/// (`...<tail>`) so basename and file extension remain intact.
fn clipHintAlloc(allocator: std.mem.Allocator, text: []const u8, max_bytes: usize) ![]u8 {
    if (text.len <= max_bytes) return allocator.dupe(u8, text);
    if (max_bytes > 3 and std.mem.indexOfAny(u8, text, "/\\") != null) {
        var start = text.len - (max_bytes - 3);
        while (start < text.len and (text[start] & 0xc0) == 0x80) : (start += 1) {}
        return allocator.print("...{s}", .{text[start..]});
    }
    return allocator.dupe(u8, clipUtf8(text, max_bytes));
}

fn clipUtf8Tail(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var start = text.len - max_bytes;
    while (start < text.len and (text[start] & 0xc0) == 0x80) : (start += 1) {}
    // Prefer starting on a clean line boundary when close.
    if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |nl| {
        if (nl + 1 < text.len and nl - start < max_bytes / 2) {
            return text[nl + 1 ..];
        }
    }
    return text[start..];
}

fn isTermByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn countTermsFast(text: []const u8) usize {
    var count: usize = 0;
    var in_term = false;
    for (text) |c| {
        if (isTermByte(c)) {
            if (!in_term) {
                count += 1;
                in_term = true;
            }
        } else {
            in_term = false;
        }
    }
    return count;
}

fn lowerAsciiAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, text.len);
    for (text, buf) |c, *dst| dst.* = std.ascii.toLower(c);
    return buf;
}

fn tokenizeLower(allocator: std.mem.Allocator, text: []const u8) ![][]u8 {
    var terms: std.ArrayList([]u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !isTermByte(text[i])) : (i += 1) {}
        const start = i;
        while (i < text.len and isTermByte(text[i])) : (i += 1) {}
        if (i > start) {
            const term = try lowerAsciiAlloc(allocator, text[start..i]);
            // Deduplicate query terms.
            var dup = false;
            for (terms.items) |existing| {
                if (std.mem.eql(u8, existing, term)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try terms.append(allocator, term);
            if (terms.items.len >= 16) break;
        }
    }
    return terms.toOwnedSlice(allocator);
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

fn countOccurrencesIgnoreCaseAscii(haystack: []const u8, needle_lower: []const u8) usize {
    if (needle_lower.len == 0 or needle_lower.len > haystack.len) return 0;
    var count: usize = 0;
    var i: usize = 0;
    const limit = haystack.len - needle_lower.len;
    while (i <= limit) {
        var j: usize = 0;
        while (j < needle_lower.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) break;
        }
        if (j == needle_lower.len) {
            count += 1;
            i += needle_lower.len;
        } else {
            i += 1;
        }
    }
    return count;
}

// ---------------------------------------------------------------------------
// Built-in Agent Tools: `context_search` and `context_read`
// ---------------------------------------------------------------------------

pub const search_tool_schema_json =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Search query (keywords, error messages, symbols, or phrases)"},"id":{"type":"string","description":"Optional indexed entry ID (e.g. ctx_1). Omit to search all indexed tool outputs in this session."},"kind":{"type":"string","enum":["any","function","type","test","heading","diff","json","diagnostic"],"description":"Optional structural section kind filter"},"symbol":{"type":"string","description":"Optional symbol, heading, or diff file name filter"},"limit":{"type":"integer","minimum":1,"maximum":20,"description":"Maximum snippets to return (default 5)"},"contextLines":{"type":"integer","minimum":0,"maximum":10,"description":"Surrounding lines per match (default 2)"}},"required":["query"],"additionalProperties":false}
;

pub const read_tool_schema_json =
    \\{"type":"object","properties":{"id":{"type":"string","description":"Indexed entry ID (e.g. ctx_1). Omit to list all indexed entries in this session."},"startLine":{"type":"integer","minimum":1,"description":"1-indexed starting line (default 1)"},"limit":{"type":"integer","minimum":1,"maximum":500,"description":"Maximum lines to read (default 100)"},"outline":{"type":"boolean","description":"When true, return only the structural outline (functions/types/headings/diff hunks) with line ranges instead of raw lines"},"symbol":{"type":"string","description":"Optional symbol, heading, or diff file name to jump directly to its exact line range"}},"additionalProperties":false}
;

pub fn makeSearchTool(a: std.mem.Allocator, store: *ContextStore) !agent.Tool {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, search_tool_schema_json, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .definition = .{
            .name = "context_search",
            .description = "Structure-aware BM25 + symbol search across large tool outputs indexed by Context Mode (ctx_N). Supports optional kind/symbol filters to find exact functions, headings, diff hunks, or errors without reloading full output.",
            .parameters = parsed.value,
        },
        .capability = .filesystem_read,
        .builtin = true,
        .read_only_concurrent = true,
        .context = store,
        .execute = executeSearch,
    };
}

pub fn makeReadTool(a: std.mem.Allocator, store: *ContextStore) !agent.Tool {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, read_tool_schema_json, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .definition = .{
            .name = "context_read",
            .description = "Read a line range, structural outline (outline=true), or specific symbol/section (symbol=...) from a Context Mode indexed tool output (ctx_N), or omit id to list all indexed entries.",
            .parameters = parsed.value,
        },
        .capability = .filesystem_read,
        .builtin = true,
        .read_only_concurrent = true,
        .context = store,
        .execute = executeRead,
    };
}

pub const ParsedSearchArgs = struct {
    query: []const u8,
    opts: ContextStore.SearchOptions,
};

pub fn parseSearchArgs(args: std.json.Value) !ParsedSearchArgs {
    if (args != .object) return error.ExpectedObject;
    var key_it = args.object.iterator();
    while (key_it.next()) |entry| {
        const k = entry.key_ptr.*;
        if (!std.mem.eql(u8, k, "query") and
            !std.mem.eql(u8, k, "id") and
            !std.mem.eql(u8, k, "kind") and
            !std.mem.eql(u8, k, "symbol") and
            !std.mem.eql(u8, k, "limit") and
            !std.mem.eql(u8, k, "contextLines"))
        {
            return error.InvalidArgument;
        }
    }
    const qv = args.object.get("query") orelse return error.MissingArgument;
    if (qv != .string) return error.ExpectedString;
    const entry_id: ?[]const u8 = if (args.object.get("id")) |iv| switch (iv) {
        .string => |s| s,
        else => return error.ExpectedString,
    } else null;
    const kind_filter: ?structure_index.SectionKind = if (args.object.get("kind")) |kv| switch (kv) {
        .string => |s| if (std.mem.eql(u8, s, "any")) null else structure_index.SectionKind.parseSchemaFilter(s) orelse return error.InvalidArgument,
        else => return error.ExpectedString,
    } else null;
    const symbol_filter: ?[]const u8 = if (args.object.get("symbol")) |sv| switch (sv) {
        .string => |s| s,
        else => return error.ExpectedString,
    } else null;
    const limit = try parseOptIntBounded(args, "limit", 5, 1, 20);
    const context_lines = try parseOptIntBounded(args, "contextLines", 2, 0, 10);
    return .{
        .query = qv.string,
        .opts = .{
            .entry_id = entry_id,
            .limit = limit,
            .context_lines = context_lines,
            .kind = kind_filter,
            .symbol = symbol_filter,
        },
    };
}

pub fn parseReadArgs(args: std.json.Value) !ContextStore.ReadOptions {
    if (args != .object) return error.ExpectedObject;
    var key_it = args.object.iterator();
    while (key_it.next()) |entry| {
        const k = entry.key_ptr.*;
        if (!std.mem.eql(u8, k, "id") and
            !std.mem.eql(u8, k, "startLine") and
            !std.mem.eql(u8, k, "limit") and
            !std.mem.eql(u8, k, "outline") and
            !std.mem.eql(u8, k, "symbol"))
        {
            return error.InvalidArgument;
        }
    }
    const entry_id: ?[]const u8 = if (args.object.get("id")) |iv| switch (iv) {
        .string => |s| s,
        else => return error.ExpectedString,
    } else null;
    const start_line = try parseOptIntBounded(args, "startLine", 1, 1, std.math.maxInt(u32));
    const limit = try parseOptIntBounded(args, "limit", 100, 1, 500);
    const outline: bool = if (args.object.get("outline")) |ov| switch (ov) {
        .bool => |b| b,
        else => return error.InvalidArgument,
    } else false;
    const symbol_name: ?[]const u8 = if (args.object.get("symbol")) |sv| switch (sv) {
        .string => |s| s,
        else => return error.ExpectedString,
    } else null;
    return .{
        .entry_id = entry_id,
        .start_line = start_line,
        .limit = limit,
        .outline = outline,
        .symbol = symbol_name,
    };
}

fn parseOptIntBounded(args: std.json.Value, key: []const u8, fallback: usize, min_val: u64, max_val: u64) !usize {
    const v = args.object.get(key) orelse return fallback;
    const n = switch (v) {
        .integer => v.integer,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidArgument,
        else => return error.InvalidArgument,
    };
    if (n < 0) return error.InvalidArgument;
    const u: u64 = @intCast(n);
    if (u < min_val or u > max_val or u > std.math.maxInt(usize)) return error.InvalidArgument;
    return @intCast(u);
}

fn executeSearch(context: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const store: *ContextStore = @ptrCast(@alignCast(context orelse return error.ContextStoreUnavailable));
    const parsed = try parseSearchArgs(args);
    const text = try store.searchWithOptionsAlloc(ctx.allocator, parsed.query, parsed.opts);
    return .{ .text = text };
}

fn executeRead(context: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const store: *ContextStore = @ptrCast(@alignCast(context orelse return error.ContextStoreUnavailable));
    const opts = try parseReadArgs(args);
    const text = try store.readWithOptionsAlloc(ctx.allocator, opts);
    return .{ .text = text };
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "context_store indexes bulky outputs, extracts signals, searches via BM25, and paginates lines" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{
        .mode = .auto,
        .threshold_bytes = 2048,
        .preview_head_bytes = 300,
        .preview_tail_bytes = 200,
    });
    defer store.deinit();

    // Small output stays verbatim.
    try std.testing.expectEqual(@as(?[]u8, null), try store.maybeIndexAlloc(a, "bash", "echo hi", "hi\n", false));
    // Excluded tool stays verbatim.
    const big_skip = try a.alloc(u8, 4096);
    defer a.free(big_skip);
    @memset(big_skip, 'a');
    try std.testing.expectEqual(@as(?[]u8, null), try store.maybeIndexAlloc(a, "context_read", "", big_skip, false));

    // Build a 120-line realistic log with an error signal in the middle and a CJK marker near the end.
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(a);
    for (1..121) |i| {
        if (i == 57) {
            try log.appendSlice(a, "error: AES_GCM_DECRYPT_FAILED at block 42 (nonce mismatch)\n");
        } else if (i == 95) {
            try log.appendSlice(a, "中文诊断标记: 密钥校验失败 key_digest=0xdeadbeef\n");
        } else {
            try log.print(a, "2026-12-13 INFO worker={d} processed batch payload=abcdefghijklmnopqrstuvwxyz\n", .{i});
        }
    }

    const digest = (try store.maybeIndexAlloc(a, "bash", "pytest -v", log.items, false)).?;
    defer a.free(digest);
    try std.testing.expect(std.mem.indexOf(u8, digest, "[Context Mode: indexed bash output as ctx_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "L57: error: AES_GCM_DECRYPT_FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "context_search(id=\"ctx_1\"") != null);
    try std.testing.expect(digest.len < log.items.len / 2);

    const st = store.stats();
    try std.testing.expectEqual(@as(usize, 1), st.indexed_count);
    try std.testing.expect(st.bytes_saved_total > 4000);
    try std.testing.expect(st.tokens_saved_estimate > 1000);

    // BM25 search finds line 57.
    const hit1 = try store.searchAlloc(a, "AES_GCM_DECRYPT_FAILED nonce", "ctx_1", 3, 1);
    defer a.free(hit1);
    try std.testing.expect(std.mem.indexOf(u8, hit1, "57: error: AES_GCM_DECRYPT_FAILED") != null);

    // Exact substring search finds CJK + hex line 95 across all entries.
    const hit2 = try store.searchAlloc(a, "密钥校验失败", null, 3, 0);
    defer a.free(hit2);
    try std.testing.expect(std.mem.indexOf(u8, hit2, "95: 中文诊断标记") != null);

    // context_read paginates accurately.
    const page = try store.readAlloc(a, "ctx_1", 56, 3);
    defer a.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "57: error: AES_GCM_DECRYPT_FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "startLine=59") != null);

    // context_read with null lists entries.
    const listed = try store.readAlloc(a, null, 1, 50);
    defer a.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "ctx_1 [bash]") != null);
}

test "context_store off mode disables indexing and max_entries evicts FIFO" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{ .mode = .off, .threshold_bytes = 1024, .max_entries = 2 });
    defer store.deinit();

    const payload = try a.alloc(u8, 4096);
    defer a.free(payload);
    @memset(payload, 'x');
    try std.testing.expectEqual(@as(?[]u8, null), try store.maybeIndexAlloc(a, "bash", "", payload, false));

    store.setMode(.on);
    for (0..3) |_| {
        const d = (try store.maybeIndexAlloc(a, "bash", "", payload, false)).?;
        a.free(d);
    }
    const st = store.stats();
    try std.testing.expectEqual(@as(usize, 3), st.indexed_count);
    try std.testing.expectEqual(@as(usize, 2), st.active_entries);
    // ctx_1 was evicted; ctx_2 and ctx_3 remain.
    const missing = try store.readAlloc(a, "ctx_1", 1, 10);
    defer a.free(missing);
    try std.testing.expect(std.mem.indexOf(u8, missing, "not found") != null);
}

test "context_store allocation failures roll back cleanly without leaking" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{ .mode = .on, .threshold_bytes = 1024, .max_entries = 4 });
    defer store.deinit();

    const payload = try a.alloc(u8, 4096);
    defer a.free(payload);
    @memset(payload, 'z');
    const d1 = (try store.maybeIndexAlloc(a, "bash", "cmd1", payload, false)).?;
    a.free(d1);
    const d2 = (try store.maybeIndexAlloc(a, "read", "src/main.zig", payload, false)).?;
    a.free(d2);

    // Exhaust every single allocation point for listSummariesAlloc.
    var fail_idx: usize = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = store.listSummariesAlloc(fa.allocator());
        if (res) |items| {
            ContextStore.freeSummaries(fa.allocator(), items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // Exhaust every single allocation point for exportEntriesAlloc.
    fail_idx = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = store.exportEntriesAlloc(fa.allocator());
        if (res) |items| {
            ContextStore.freeSerializedEntries(fa.allocator(), items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // Exhaust every store-side allocation point (including entries.ensureUnusedCapacity)
    // while out_allocator succeeds, proving `digest` is freed on error.
    fail_idx = 0;
    while (fail_idx < 12) : (fail_idx += 1) {
        var store_fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        var fresh = ContextStore.init(store_fa.allocator(), std.testing.io, .{ .mode = .on, .threshold_bytes = 1024, .max_entries = 4 });
        defer fresh.deinit();
        const res = fresh.maybeIndexAlloc(a, "bash", "hint", payload, false);
        if (res) |maybe_digest| {
            if (maybe_digest) |dg| a.free(dg);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

test "context_store Context Mode 2.0 extracts structural outline, boosts symbols, and supports outline/symbol read" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{
        .mode = .on,
        .threshold_bytes = 1024,
        .preview_head_bytes = 250,
        .preview_tail_bytes = 150,
    });
    defer store.deinit();

    var zig_src: std.ArrayList(u8) = .empty;
    defer zig_src.deinit(a);
    try zig_src.appendSlice(a, "const std = @import(\"std\");\n\npub const Router = struct {\n");
    for (0..45) |i| {
        try zig_src.print(a, "    // padding comment line {d} for realistic source size in Router\n", .{i});
    }
    try zig_src.appendSlice(a,
        \\    pub fn resolveFallbackChain(self: *Router, err_code: []const u8) bool {
        \\        _ = self;
        \\        return std.mem.eql(u8, err_code, "429");
        \\    }
        \\};
        \\
        \\test "router handles fallback" {
        \\    var r: Router = .{};
        \\    try std.testing.expect(r.resolveFallbackChain("429"));
        \\}
        \\
    );

    const digest = (try store.maybeIndexAlloc(a, "read", "src/runtime/router.zig", zig_src.items, false)).?;
    defer a.free(digest);
    try std.testing.expect(std.mem.indexOf(u8, digest, "Structure outline") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "fn Router.resolveFallbackChain") != null);

    // Outline read returns compact symbol list without raw code body.
    const outline = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_1", .outline = true });
    defer a.free(outline);
    try std.testing.expect(std.mem.indexOf(u8, outline, "type Router") != null);
    try std.testing.expect(std.mem.indexOf(u8, outline, "fn Router.resolveFallbackChain") != null);
    try std.testing.expect(std.mem.indexOf(u8, outline, "test router handles fallback") != null);

    // Direct symbol read jumps straight to the method body.
    const sym_read = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_1", .symbol = "resolveFallbackChain" });
    defer a.free(sym_read);
    try std.testing.expect(std.mem.indexOf(u8, sym_read, "fn Router.resolveFallbackChain") != null);
    try std.testing.expect(std.mem.indexOf(u8, sym_read, "std.mem.eql(u8, err_code, \"429\")") != null);

    // Structure-aware BM25 search with kind filter finds the function using split camelCase query.
    const hit = try store.searchWithOptionsAlloc(a, "fallback chain", .{ .entry_id = "ctx_1", .kind = .function });
    defer a.free(hit);
    try std.testing.expect(std.mem.indexOf(u8, hit, "in fn Router.resolveFallbackChain") != null);
}

test "context_store deduplicates nested sections, avoids padding symbol-boost spam, and caps outline pagination" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{
        .mode = .on,
        .threshold_bytes = 512,
        .preview_head_bytes = 120,
        .preview_tail_bytes = 80,
    });
    defer store.deinit();

    // 1. Nested Python class + method: single occurrence inside method returns ONE deduplicated hit labeled `fn Parent.foo`.
    var py: std.ArrayList(u8) = .empty;
    defer py.deinit(a);
    try py.appendSlice(a, "class Parent:\n    def foo(self):\n        return 'UNIQUE_NESTED_TOKEN'\n");
    for (0..40) |i| {
        try py.print(a, "    # filler padding comment line {d} for threshold size\n", .{i});
    }
    const d_py = (try store.maybeIndexAlloc(a, "read", "src/nested.py", py.items, false)).?;
    defer a.free(d_py);

    const nested_hit = try store.searchWithOptionsAlloc(a, "UNIQUE_NESTED_TOKEN", .{ .entry_id = "ctx_1", .limit = 5 });
    defer a.free(nested_hit);
    try std.testing.expect(std.mem.indexOf(u8, nested_hit, "Found 1 matching snippet(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, nested_hit, "in fn Parent.foo") != null);

    // 2. Large function followed by 200 padding lines: searching its name returns ONE snippet (header), not every split chunk.
    var big_fn: std.ArrayList(u8) = .empty;
    defer big_fn.deinit(a);
    try big_fn.appendSlice(a, "pub fn uniqueMegaHandler() void {\n");
    for (0..200) |i| {
        try big_fn.print(a, "    // boring padding comment line {d}\n", .{i});
    }
    try big_fn.appendSlice(a, "}\n");
    const d_big = (try store.maybeIndexAlloc(a, "read", "src/big.zig", big_fn.items, false)).?;
    defer a.free(d_big);

    const fn_hit = try store.searchWithOptionsAlloc(a, "uniqueMegaHandler", .{ .entry_id = "ctx_2", .limit = 20 });
    defer a.free(fn_hit);
    try std.testing.expect(std.mem.indexOf(u8, fn_hit, "Found 1 matching snippet(s)") != null);

    // 3. 512 long-name sections outline stays <= 16 KiB and supports startLine pagination + huge startLine bounds check.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(a);
    for (0..520) |i| {
        try many.print(a, "pub fn very_long_structural_function_identifier_padding_name_for_budget_check_{d:0>4}() void {{}}\n", .{i});
    }
    const d_many = (try store.maybeIndexAlloc(a, "read", "src/many.zig", many.items, false)).?;
    defer a.free(d_many);

    const outline_p1 = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_3", .outline = true, .limit = 500 });
    defer a.free(outline_p1);
    try std.testing.expect(outline_p1.len <= 16 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, outline_p1, "startLine=") != null);

    const huge_start = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_3", .start_line = std.math.maxInt(u32), .limit = 100 });
    defer a.free(huge_start);
    try std.testing.expect(std.mem.indexOf(u8, huge_start, "is past end") != null);

    // 4. Two nearby Python functions (lines 2 & 5) with default contextLines=2 return BOTH snippets.
    var nearby: std.ArrayList(u8) = .empty;
    defer nearby.deinit(a);
    try nearby.appendSlice(a, "def alpha():\n    return 'SHARED_NEEDLE'\n\ndef beta():\n    return 'SHARED_NEEDLE'\n");
    for (0..40) |i| try nearby.print(a, "# padding line {d} to pass indexing threshold cleanly\n", .{i});
    const d_near = (try store.maybeIndexAlloc(a, "read", "src/nearby.py", nearby.items, false)).?;
    defer a.free(d_near);

    const near_hits = try store.searchWithOptionsAlloc(a, "SHARED_NEEDLE", .{ .entry_id = "ctx_4", .kind = .function, .context_lines = 2, .limit = 5 });
    defer a.free(near_hits);
    try std.testing.expect(std.mem.indexOf(u8, near_hits, "Found 2 matching snippet(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, near_hits, "in fn alpha") != null);
    try std.testing.expect(std.mem.indexOf(u8, near_hits, "in fn beta") != null);

    // 5. Minified JSON: key byte ranges isolate sibling values and cap huge single-line reads <= 16 KiB.
    var min_json: std.ArrayList(u8) = .empty;
    defer min_json.deinit(a);
    try min_json.appendSlice(a, "{\"first\":\"no\",\"second\":\"uniquephrase\",\"huge\":\"");
    for (0..25000) |_| try min_json.append(a, 'Z');
    try min_json.appendSlice(a, "\"}");
    const d_json = (try store.maybeIndexAlloc(a, "read", "data/minified.json", min_json.items, false)).?;
    defer a.free(d_json);

    const wrong_key = try store.searchWithOptionsAlloc(a, "uniquephrase", .{ .entry_id = "ctx_5", .kind = .json_key, .symbol = "first" });
    defer a.free(wrong_key);
    try std.testing.expect(std.mem.indexOf(u8, wrong_key, "No matches") != null);

    const right_key = try store.searchWithOptionsAlloc(a, "uniquephrase", .{ .entry_id = "ctx_5", .kind = .json_key, .symbol = "second" });
    defer a.free(right_key);
    try std.testing.expect(std.mem.indexOf(u8, right_key, "in key second") != null);

    const read_first = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_5", .symbol = "first" });
    defer a.free(read_first);
    try std.testing.expect(read_first.len < 512);
    try std.testing.expect(std.mem.indexOf(u8, read_first, "\"first\":\"no\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, read_first, "uniquephrase") == null);

    const read_raw = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_5", .start_line = 1, .limit = 1 });
    defer a.free(read_raw);
    try std.testing.expect(read_raw.len <= 16 * 1024);

    // 6. R3-5: Python class with distinct match on line 2 AND inside method on line 21 (contextLines=0) returns BOTH.
    var py_nested: std.ArrayList(u8) = .empty;
    defer py_nested.deinit(a);
    try py_nested.appendSlice(a, "class Worker:\n    needle = 'class_level'\n");
    for (0..17) |i| try py_nested.print(a, "    pad_{d} = {d}\n", .{ i, i });
    try py_nested.appendSlice(a, "    def run(self):\n        return needle\n");
    for (0..40) |i| try py_nested.print(a, "# trailing padding line {d} for indexing threshold\n", .{i});
    const d_py_nested = (try store.maybeIndexAlloc(a, "read", "src/worker.py", py_nested.items, false)).?;
    defer a.free(d_py_nested);

    const both_hits = try store.searchWithOptionsAlloc(a, "needle", .{ .entry_id = "ctx_6", .context_lines = 0, .limit = 5 });
    defer a.free(both_hits);
    try std.testing.expect(std.mem.indexOf(u8, both_hits, "Found 2 matching snippet(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, both_hits, "2:     needle = 'class_level'") != null);
    try std.testing.expect(std.mem.indexOf(u8, both_hits, "21:         return needle") != null);

    // 7. R3-6: Multiline JSON key sharing a line with sibling key isolates search, full symbol read, and limit=1 read.
    var ml_json: std.ArrayList(u8) = .empty;
    defer ml_json.deinit(a);
    try ml_json.appendSlice(a, "{\"first\":[\n  1, 2],\"second\":\"uniquephrase\",\"pad\":\"");
    for (0..2200) |_| try ml_json.append(a, 'p');
    try ml_json.appendSlice(a, "\"}");
    const d_ml = (try store.maybeIndexAlloc(a, "read", "data/multi.json", ml_json.items, false)).?;
    defer a.free(d_ml);

    const ml_wrong = try store.searchWithOptionsAlloc(a, "uniquephrase", .{ .entry_id = "ctx_7", .symbol = "first" });
    defer a.free(ml_wrong);
    try std.testing.expect(std.mem.indexOf(u8, ml_wrong, "No matches") != null);

    const ml_read_first = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_7", .symbol = "first" });
    defer a.free(ml_read_first);
    try std.testing.expect(std.mem.indexOf(u8, ml_read_first, "1: \"first\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, ml_read_first, "2:   1, 2]") != null);
    try std.testing.expect(std.mem.indexOf(u8, ml_read_first, "uniquephrase") == null);

    const ml_read_lim1 = try store.readWithOptionsAlloc(a, .{ .entry_id = "ctx_7", .symbol = "first", .limit = 1 });
    defer a.free(ml_read_lim1);
    try std.testing.expect(std.mem.indexOf(u8, ml_read_lim1, "1: \"first\":[") != null);
    try std.testing.expect(std.mem.indexOf(u8, ml_read_lim1, "2: ") == null);

    // 8. R3-6: Minified JSON with >512 keys keeps keys past #512 searchable via uncovered byte-gap chunks.
    var big_keys: std.ArrayList(u8) = .empty;
    defer big_keys.deinit(a);
    try big_keys.append(a, '{');
    for (0..550) |i| {
        if (i > 0) try big_keys.append(a, ',');
        if (i == 530) {
            try big_keys.appendSlice(a, "\"k530\":\"BEYOND_512_KEY_NEEDLE\"");
        } else {
            try big_keys.print(a, "\"k{d}\":\"val{d}\"", .{ i, i });
        }
    }
    try big_keys.append(a, '}');
    const d_big_keys = (try store.maybeIndexAlloc(a, "read", "data/many_keys.json", big_keys.items, false)).?;
    defer a.free(d_big_keys);

    const tail_hit = try store.searchWithOptionsAlloc(a, "BEYOND_512_KEY_NEEDLE", .{ .entry_id = "ctx_8" });
    defer a.free(tail_hit);
    try std.testing.expect(std.mem.indexOf(u8, tail_hit, "Found 1 matching snippet(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, tail_hit, "No matches") == null);
    try std.testing.expect(std.mem.indexOf(u8, tail_hit, "BEYOND_512_KEY_NEEDLE") != null);

    // 8b. R4-5: Unique token straddling the 4096-byte fallback split boundary after key #512 is STILL found
    // and displayed centered in the 400-byte snippet (not clipped out!).
    var split_json: std.ArrayList(u8) = .empty;
    defer split_json.deinit(a);
    try split_json.append(a, '{');
    for (0..512) |i| {
        if (i > 0) try split_json.append(a, ',');
        try split_json.print(a, "\"k{d}\":\"v{d}\"", .{ i, i });
    }
    try split_json.appendSlice(a, ",\"longval\":\"");
    // Pad ~4080 bytes so BOUNDARY_SPLIT_TOKEN straddles byte 4096 of the uncovered tail!
    for (0..4080) |_| try split_json.append(a, 'a');
    try split_json.appendSlice(a, "BOUNDARY_SPLIT_TOKEN");
    for (0..600) |_| try split_json.append(a, 'b');
    try split_json.appendSlice(a, "\"}");
    const d_split = (try store.maybeIndexAlloc(a, "read", "data/split.json", split_json.items, false)).?;
    defer a.free(d_split);

    const split_hit = try store.searchWithOptionsAlloc(a, "BOUNDARY_SPLIT_TOKEN", .{ .entry_id = "ctx_9" });
    defer a.free(split_hit);
    try std.testing.expect(std.mem.indexOf(u8, split_hit, "Found 1 matching snippet(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, split_hit, "No matches") == null);
    try std.testing.expect(std.mem.indexOf(u8, split_hit, "BOUNDARY_SPLIT_TOKEN") != null);

    // 9. R3-9 + R4-8: restoreEntryWithKind enforces policy.max_entries, and maybeIndexAlloc rejects
    // single entries larger than policy.max_total_bytes WITHOUT evicting live entries.
    var capped = ContextStore.init(a, std.testing.io, .{ .mode = .on, .threshold_bytes = 1024, .on_threshold_bytes = 1024, .max_entries = 2, .max_total_bytes = 4096 });
    defer capped.deinit();
    try capped.restoreEntryWithKind("ctx_1", "read", "a.txt", "a", 1, false, .plain);
    const huge_single = try a.alloc(u8, 5000);
    defer a.free(huge_single);
    @memset(huge_single, 'X');
    try std.testing.expectEqual(@as(?[]u8, null), try capped.maybeIndexAlloc(a, "read", "huge.txt", huge_single, false));
    try std.testing.expectEqual(@as(usize, 1), capped.entries.items.len);
    try capped.restoreEntryWithKind("ctx_2", "read", "b.txt", "b", 1, false, .plain);
    try std.testing.expectError(error.ContextBudgetExceeded, capped.restoreEntryWithKind("ctx_3", "read", "c.txt", "c", 1, false, .plain));
}
