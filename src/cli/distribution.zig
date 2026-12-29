//! Shared by the build script and the updater. Only validated identifiers
//! become user profile names, release paths or download URLs.
const std = @import("std");

fn decimal(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn developmentId(version: []const u8) error{InvalidUpdateVersion}![]const u8 {
    const invalid = error.InvalidUpdateVersion;
    if (version.len > 64) return invalid;
    const parsed = std.SemanticVersion.parse(version) catch return invalid;
    if (parsed.build != null) return invalid;
    var parts = std.mem.splitScalar(u8, parsed.pre orelse return invalid, '.');
    const channel = parts.first();
    const id = parts.next() orelse return invalid;
    const run = parts.next() orelse return invalid;
    const sha = parts.next() orelse return invalid;
    if (parts.next() != null or !decimal(id) or !decimal(run) or run[0] == '0') return invalid;
    if (sha.len != 13 or sha[0] != 'g') return invalid;
    for (sha[1..]) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return invalid;
    if (std.mem.eql(u8, channel, "nightly") and id.len == 8) return "nightly";
    if (std.mem.eql(u8, channel, "pr") and id[0] != '0') return id;
    return invalid;
}
