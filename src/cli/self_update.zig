//! Self-updater (`zpi update` and `zpi update --plugins`).
const builtin = @import("builtin");
const build_options = @import("build_options");
const std = @import("std");
const distribution = @import("distribution.zig");
const mcp_config = @import("mcp_config");
const plugin_install = @import("plugin_install.zig");

const repo_url = "https://github.com/syuchua/zpi";
const nightly_api = "https://api.github.com/repos/syuchua/zpi/releases/tags/nightly";
const max_archive_bytes: usize = 64 * 1024 * 1024;

pub const update_help = if (std.mem.startsWith(u8, build_options.agent_profile, "pr-"))
    \\Usage:
    \\  zpi update --only-plugins [--check]
    \\
    \\PR previews do not support binary self-update. Download a newer preview
    \\from the pull request's GitHub Actions run.
    \\
else
    std.fmt.comptimePrint(
        \\Usage:
        \\  {[cmd]s} update [options]
        \\
        \\Options:
        \\  --check            Check for updates without modifying files
        \\  --version VERSION  Install a specific version from this channel
        \\  --plugins          Also update plugins installed via `{[cmd]s} plugin install`
        \\  --only-plugins     Update only managed plugins
        \\  -h, --help         Show this help
        \\
        \\Examples:
        \\  {[cmd]s} update
        \\  {[cmd]s} update --check
        \\  {[cmd]s} update --plugins
        \\  {[cmd]s} update --only-plugins
        \\  {[cmd]s} update --version {[version]s}
        \\
    , .{ .cmd = build_options.command, .version = if (std.mem.eql(u8, build_options.agent_profile, "nightly")) "0.6.6-nightly.20261229.42.g123456789abc" else "v0.3.4" });

pub const Options = struct {
    check_only: bool = false,
    version_override: ?[]const u8 = null,
    include_plugins: bool = false,
    only_plugins: bool = false,
    print_help: bool = false,
};

pub fn parseArgs(args: []const [:0]const u8) !Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            opts.print_help = true;
        } else if (std.mem.eql(u8, arg, "--check")) {
            opts.check_only = true;
        } else if (std.mem.eql(u8, arg, "--plugins")) {
            opts.include_plugins = true;
        } else if (std.mem.eql(u8, arg, "--only-plugins")) {
            opts.only_plugins = true;
            opts.include_plugins = true;
        } else if (std.mem.eql(u8, arg, "--version")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.version_override = args[i];
        } else if (std.mem.startsWith(u8, arg, "--version=")) {
            opts.version_override = arg["--version=".len..];
        } else {
            return error.InvalidUpdateArguments;
        }
    }
    return opts;
}

pub fn releasePlatformFor(
    comptime os_tag: std.Target.Os.Tag,
    comptime arch: std.Target.Cpu.Arch,
    comptime abi: std.Target.Abi,
    comptime enable_tui: bool,
) ![]const u8 {
    return comptime switch (os_tag) {
        .macos => switch (arch) {
            .aarch64 => "macos-arm64",
            .x86_64 => "macos-x64",
            else => error.UnsupportedPlatform,
        },
        .linux => blk: {
            const base = switch (arch) {
                .x86_64 => if (abi.isMusl()) "linux-x64-musl" else "linux-x64-gnu",
                .aarch64 => if (abi.isMusl()) "linux-arm64-musl" else "linux-arm64-gnu",
                else => break :blk error.UnsupportedPlatform,
            };
            break :blk if (enable_tui) base else base ++ "-headless";
        },
        .windows => switch (arch) {
            .x86_64 => "windows-x64",
            .aarch64 => "windows-arm64",
            else => error.UnsupportedPlatform,
        },
        else => error.UnsupportedPlatform,
    };
}

pub fn hostReleasePlatform() ![]const u8 {
    return releasePlatformFor(builtin.os.tag, builtin.cpu.arch, builtin.abi, build_options.enable_tui);
}

pub fn normalizeVersion(raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const stripped = if (std.mem.startsWith(u8, trimmed, "v")) trimmed[1..] else trimmed;
    if (stripped.len == 0 or stripped.len > 64) return error.InvalidUpdateVersion;
    const ver = std.SemanticVersion.parse(stripped) catch return error.InvalidUpdateVersion;
    if (ver.pre) |pre| {
        if (std.mem.startsWith(u8, pre, "nightly.") or std.mem.eql(u8, pre, "nightly") or
            std.mem.startsWith(u8, pre, "pr.") or std.mem.eql(u8, pre, "pr"))
            _ = try distribution.developmentId(stripped);
    }
    return stripped;
}

pub fn parseChecksumFile(content: []const u8, expected_archive: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0 or std.mem.indexOfScalar(u8, trimmed, '\n') != null) return error.UpdateChecksumMismatch;
    var parts = std.mem.tokenizeAny(u8, trimmed, " \t");
    const hash = parts.next() orelse return error.UpdateChecksumMismatch;
    const filename = parts.next() orelse return error.UpdateChecksumMismatch;
    if (parts.next() != null) return error.UpdateChecksumMismatch;
    if (hash.len != 64 or !std.mem.eql(u8, filename, expected_archive)) return error.UpdateChecksumMismatch;
    for (hash) |c| if (!std.ascii.isHex(c)) return error.UpdateChecksumMismatch;
    return hash;
}

pub fn run(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    current_version: []const u8,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    const opts = try parseArgs(args);
    if (opts.print_help) {
        try writer.writeAll(update_help);
        return;
    }

    if (!opts.only_plugins) {
        try updateBinary(io, a, launch_cwd, env, current_version, opts, writer);
    }

    if (opts.include_plugins) {
        const agent_dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        if (opts.check_only) {
            try writer.print("Managed plugins directory: {s}/plugins (run without --check to update)\n", .{agent_dir});
            return;
        }
        try writer.writeAll("Updating managed plugins...\n");
        const outcome = try plugin_install.updateManagedPlugins(a, io, launch_cwd, env, agent_dir, null, writer);
        if (outcome.updated + outcome.skipped + outcome.failed > 0) {
            try writer.print("Plugin update complete: {d} updated, {d} skipped, {d} failed\n", .{
                outcome.updated,
                outcome.skipped,
                outcome.failed,
            });
        }
        if (outcome.failed > 0) return error.PluginInstallFailed;
    }
}

fn updateError(err: anyerror) error{ OutOfMemory, Canceled, UpdateFailed } {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => error.UpdateFailed,
    };
}

// The release title switches only after all versioned assets have been uploaded.
fn nightlyVersion(a: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const Release = struct { name: []const u8, prerelease: bool, tag_name: []const u8 };
    const release = std.json.parseFromSliceLeaky(Release, a, raw, .{ .ignore_unknown_fields = true }) catch |err| return updateError(err);
    const prefix = "Zpi Nightly v";
    if (!release.prerelease or !std.mem.eql(u8, release.tag_name, "nightly") or
        !std.mem.startsWith(u8, release.name, prefix)) return error.UpdateFailed;
    const version = release.name[prefix.len..];
    if (!std.mem.eql(u8, try distribution.developmentId(version), "nightly")) return error.InvalidUpdateVersion;
    return version;
}

fn resolveLatestVersion(a: std.mem.Allocator, io: std.Io, launch_cwd: []const u8, env: *const std.process.Environ.Map, nightly: bool) ![]const u8 {
    if (env.get("ZPI_UPDATE_LATEST_VERSION")) |override| {
        if (override.len > 0) return try normalizeVersion(override);
    }
    if (nightly) {
        const result = std.process.run(a, io, .{
            .argv = &.{ "curl", "-q", "--proto", "=https", "--proto-redir", "=https", "-fsSL", "--retry", "2", "--max-time", "30", nightly_api },
            .cwd = .{ .path = launch_cwd },
            .environ_map = env,
            .stdout_limit = .limited(1024 * 1024),
            .stderr_limit = .limited(4096),
        }) catch |err| return updateError(err);
        if (result.term != .exited or result.term.exited != 0) return error.UpdateFailed;
        return nightlyVersion(a, result.stdout);
    }
    const latest_url = repo_url ++ "/releases/latest";
    const null_device = if (builtin.os.tag == .windows) "NUL" else "/dev/null";
    const run_res = std.process.run(a, io, .{
        .argv = &.{
            "curl",             "-q",
            "--proto",          "=https",
            "--proto-redir",    "=https",
            "-fsSL",            "--retry",
            "2",                "--connect-timeout",
            "15",               "--max-time",
            "30",               "-o",
            null_device,        "-w",
            "%{url_effective}", latest_url,
        },
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| return updateError(err);
    const ok = switch (run_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.UpdateFailed;
    const effective = std.mem.trim(u8, run_res.stdout, " \t\r\n");
    const marker = "/releases/tag/";
    const idx = std.mem.lastIndexOf(u8, effective, marker) orelse return error.UpdateFailed;
    return try normalizeVersion(effective[idx + marker.len ..]);
}

fn fetchBytes(a: std.mem.Allocator, io: std.Io, launch_cwd: []const u8, env: *const std.process.Environ.Map, url: []const u8, tmp_file: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, url, "file://")) {
        return std.Io.Dir.cwd().readFileAlloc(io, url["file://".len..], a, .limited(max_archive_bytes + 1)) catch |err| return updateError(err);
    }
    if (!std.mem.startsWith(u8, url, "https://")) return error.UpdateFailed;
    defer std.Io.Dir.cwd().deleteFile(io, tmp_file) catch {};
    const run_res = std.process.run(a, io, .{
        .argv = &.{
            "curl",          "-q",
            "--proto",       "=https",
            "--proto-redir", "=https",
            "-fsSL",         "--retry",
            "3",             "--connect-timeout",
            "15",            "--max-time",
            "300",           "-o",
            tmp_file,        url,
        },
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| return updateError(err);
    const ok = switch (run_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!ok) return error.UpdateFailed;
    return std.Io.Dir.cwd().readFileAlloc(io, tmp_file, a, .limited(max_archive_bytes + 1)) catch |err| return updateError(err);
}

fn updateBinary(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    current_version: []const u8,
    opts: Options,
    writer: *std.Io.Writer,
) !void {
    const platform = try hostReleasePlatform();
    const current_ver = std.SemanticVersion.parse(try normalizeVersion(current_version)) catch return error.UpdateFailed;
    const nightly = std.mem.startsWith(u8, current_ver.pre orelse "", "nightly.");
    if (std.mem.startsWith(u8, current_ver.pre orelse "", "pr.")) return error.PreviewUpdateUnsupported;
    const target_version = if (opts.version_override) |v|
        try normalizeVersion(v)
    else
        try resolveLatestVersion(a, io, launch_cwd, env, nightly);

    const target_ver = std.SemanticVersion.parse(target_version) catch return error.InvalidUpdateVersion;
    const target_pre = target_ver.pre orelse "";
    if (std.mem.startsWith(u8, target_pre, "pr.") or
        nightly != std.mem.startsWith(u8, target_pre, "nightly.")) return error.UpdateChannelMismatch;
    const command = build_options.command;
    const cmp = target_ver.order(current_ver);

    if (opts.check_only) {
        if (cmp == .gt) {
            try writer.print("Update available: zpi {s} -> {s} ({s})\nRun `{s} update` to install.\n", .{ current_version, target_version, platform, command });
        } else if (cmp == .eq) {
            try writer.print("zpi {s} is already up to date ({s}).\n", .{ current_version, platform });
        } else {
            try writer.print("Current zpi {s} is newer than {s} ({s}).\n", .{ current_version, target_version, platform });
        }
        return;
    }

    if (cmp == .lt and nightly and opts.version_override == null) return error.UpdateFailed;
    if (cmp == .eq and opts.version_override == null) {
        try writer.print("zpi {s} is already up to date ({s}).\n", .{ current_version, platform });
        return;
    }

    const is_windows = comptime builtin.os.tag == .windows;
    const home = @import("platform").env.homeDir(env) orelse return error.MissingHome;
    const local_root = if (env.get("ZPI_INSTALL_ROOT")) |r|
        if (r.len > 0) r else if (is_windows) blk: {
            if (env.get("LOCALAPPDATA")) |lad| {
                if (lad.len > 0) break :blk try std.fs.path.join(a, &.{ lad, "Programs", "zpi" });
            }
            break :blk try std.fs.path.join(a, &.{ home, "AppData", "Local", "Programs", "zpi" });
        } else try std.fs.path.join(a, &.{ home, ".local" })
    else if (is_windows) blk: {
        if (env.get("LOCALAPPDATA")) |lad| {
            if (lad.len > 0) break :blk try std.fs.path.join(a, &.{ lad, "Programs", "zpi" });
        }
        break :blk try std.fs.path.join(a, &.{ home, "AppData", "Local", "Programs", "zpi" });
    } else try std.fs.path.join(a, &.{ home, ".local" });
    const opt_dir = try std.fs.path.join(a, &.{ local_root, "opt", command });
    const bin_dir = try std.fs.path.join(a, &.{ local_root, "bin" });
    const bin_name = if (is_windows) "zpi.exe" else "zpi";
    const link_name = if (is_windows) try a.print("{s}.exe", .{command}) else command;
    const link_path = try std.fs.path.join(a, &.{ bin_dir, link_name });
    try std.Io.Dir.cwd().createDirPath(io, opt_dir);
    try std.Io.Dir.cwd().createDirPath(io, bin_dir);

    // Match install.sh safety check on POSIX: refuse to overwrite a regular non-symlink binary.
    if (!is_windows) {
        if (std.Io.Dir.cwd().statFile(io, link_path, .{ .follow_symlinks = false })) |st| {
            if (st.kind != .sym_link) return error.UpdateRefusedNonSymlink;
        } else |_| {}
    }

    const release_name = try std.fmt.allocPrint(a, "zpi-{s}-{s}", .{ target_version, platform });
    const archive_name = try std.fmt.allocPrint(a, "{s}{s}", .{ release_name, if (is_windows) ".zip" else ".tar.gz" });
    const override = env.get("ZPI_UPDATE_BASE_URL") orelse "";
    const base_url = if (override.len > 0)
        std.mem.trimEnd(u8, override, "/")
    else if (nightly)
        repo_url ++ "/releases/download/nightly"
    else
        try a.print("{s}/releases/download/v{s}", .{ repo_url, target_version });

    const archive_url = try std.fmt.allocPrint(a, "{s}/{s}", .{ base_url, archive_name });
    const checksum_url = try std.fmt.allocPrint(a, "{s}/{s}.sha256", .{ base_url, archive_name });

    var rand: [8]u8 = undefined;
    io.random(&rand);
    const stage_name = try std.fmt.allocPrint(a, ".update-{x}", .{&rand});
    const stage_dir = try std.fs.path.join(a, &.{ opt_dir, stage_name });
    defer std.Io.Dir.cwd().deleteTree(io, stage_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, stage_dir);

    const tmp_archive = try std.fs.path.join(a, &.{ stage_dir, archive_name });
    const tmp_sha = try std.fs.path.join(a, &.{ stage_dir, "archive.sha256" });
    const tmp_dl = try std.fs.path.join(a, &.{ stage_dir, "dl.tmp" });

    const sha_bytes = try fetchBytes(a, io, launch_cwd, env, checksum_url, tmp_sha);
    const expected_hash = try parseChecksumFile(sha_bytes, archive_name);
    const archive_bytes = try fetchBytes(a, io, launch_cwd, env, archive_url, tmp_dl);
    if (!plugin_install.verifySha256(archive_bytes, expected_hash)) return error.UpdateChecksumMismatch;

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_archive, .data = archive_bytes });
    const extract_dir = try std.fs.path.join(a, &.{ stage_dir, "extract" });
    try std.Io.Dir.cwd().createDirPath(io, extract_dir);

    const tar_argv: []const []const u8 = if (is_windows)
        &.{ "tar", "-xf", tmp_archive, "-C", extract_dir }
    else
        &.{ "tar", "-xzf", tmp_archive, "-C", extract_dir };
    const tar_res = std.process.run(a, io, .{
        .argv = tar_argv,
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| return updateError(err);
    const tar_ok = switch (tar_res.term) {
        .exited => |code| code == 0,
        else => false,
    };
    if (!tar_ok) return error.UpdateFailed;

    const extracted_runtime = try std.fs.path.join(a, &.{ extract_dir, release_name });
    const extracted_bin = try std.fs.path.join(a, &.{ extracted_runtime, "bin", bin_name });
    const bin_stat = std.Io.Dir.cwd().statFile(io, extracted_bin, .{}) catch |err| return updateError(err);
    if (bin_stat.kind != .file) return error.UpdateFailed;

    // Verify extracted binary runs and reports the exact expected version.
    const ver_res = std.process.run(a, io, .{
        .argv = &.{ extracted_bin, "--version" },
        .cwd = .{ .path = launch_cwd },
        .environ_map = env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(1024),
    }) catch |err| return updateError(err);
    const expected_ver_line = try std.fmt.allocPrint(a, "zpi {s}", .{target_version});
    if (ver_res.term != .exited or ver_res.term.exited != 0 or
        !std.mem.eql(u8, std.mem.trim(u8, ver_res.stdout, " \t\r\n"), expected_ver_line))
    {
        return error.UpdateFailed;
    }

    if (is_windows) {
        const runtime = try std.fs.path.join(a, &.{ opt_dir, try a.print("{s}-{s}", .{ target_version, platform }) });
        try installWindowsRuntime(io, a, stage_dir, extracted_runtime, runtime, link_path);
    } else {
        var rand2: [6]u8 = undefined;
        io.random(&rand2);
        const dest_parent = try std.fmt.allocPrint(a, "{s}/{s}-{s}.{x}", .{ opt_dir, target_version, platform, &rand2 });
        try std.Io.Dir.cwd().createDirPath(io, dest_parent);
        const dest_runtime = try std.fs.path.join(a, &.{ dest_parent, "runtime" });
        try std.Io.Dir.rename(std.Io.Dir.cwd(), extracted_runtime, std.Io.Dir.cwd(), dest_runtime, io);

        const target_bin = try std.fs.path.join(a, &.{ dest_runtime, "bin", bin_name });
        const tmp_link = try std.fmt.allocPrint(a, "{s}/.zpi-link-{x}", .{ bin_dir, &rand2 });
        defer std.Io.Dir.cwd().deleteFile(io, tmp_link) catch {};
        try std.Io.Dir.cwd().symLink(io, target_bin, tmp_link, .{});
        try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_link, std.Io.Dir.cwd(), link_path, io);
    }

    try writer.print("Updated Zpi {s} -> {s} ({s}) at {s}\n", .{ current_version, target_version, platform, link_path });
}

const win32 = if (builtin.os.tag == .windows) struct {
    const MOVEFILE_REPLACE_EXISTING: u32 = 0x00000001;
    const ERROR_FILE_NOT_FOUND: u32 = 2;
    const ERROR_PATH_NOT_FOUND: u32 = 3;
    const ERROR_ACCESS_DENIED: u32 = 5;
    const ERROR_NOT_SAME_DEVICE: u32 = 17;
    const ERROR_SHARING_VIOLATION: u32 = 32;
    const ERROR_LOCK_VIOLATION: u32 = 33;
    const ERROR_FILE_EXISTS: u32 = 80;
    const ERROR_ALREADY_EXISTS: u32 = 183;

    extern "kernel32" fn MoveFileExW(
        lpExistingFileName: [*:0]const u16,
        lpNewFileName: ?[*:0]const u16,
        dwFlags: u32,
    ) callconv(.winapi) i32;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
} else struct {};

fn toWin32PathZ(a: std.mem.Allocator, path: []const u8) ![:0]u16 {
    const normalized = try a.dupe(u8, path);
    defer a.free(normalized);
    for (normalized) |*c| {
        if (c.* == '/') c.* = '\\';
    }
    return std.unicode.utf8ToUtf16LeAllocZ(a, normalized);
}

// On Windows, `std.Io.Dir.rename` opens the source with `GENERIC_WRITE`, which
// fails with `STATUS_SHARING_VIOLATION` (`error.FileBusy`) on a running EXE.
// `MoveFileExW` opens with `DELETE | SYNCHRONIZE`, allowing both the swap and
// rollback of the active executable.
fn renamePath(io: std.Io, a: std.mem.Allocator, source: []const u8, dest: []const u8, replace_existing: bool) !void {
    if (comptime builtin.os.tag != .windows) {
        return std.Io.Dir.cwd().rename(source, std.Io.Dir.cwd(), dest, io);
    }

    const src_w = try toWin32PathZ(a, source);
    defer a.free(src_w);
    const dst_w = try toWin32PathZ(a, dest);
    defer a.free(dst_w);
    const flags: u32 = if (replace_existing) win32.MOVEFILE_REPLACE_EXISTING else 0;

    var attempt: u6 = 0;
    while (true) {
        if (win32.MoveFileExW(src_w.ptr, dst_w.ptr, flags) != 0) return;
        switch (win32.GetLastError()) {
            win32.ERROR_FILE_NOT_FOUND, win32.ERROR_PATH_NOT_FOUND => return error.FileNotFound,
            win32.ERROR_NOT_SAME_DEVICE => return error.CrossDevice,
            win32.ERROR_FILE_EXISTS, win32.ERROR_ALREADY_EXISTS => return error.PathAlreadyExists,
            win32.ERROR_ACCESS_DENIED, win32.ERROR_SHARING_VIOLATION, win32.ERROR_LOCK_VIOLATION => |code| {
                if (attempt < 5) {
                    io.sleep(.fromMilliseconds(@as(i64, 10) << attempt), .awake) catch {};
                    attempt += 1;
                    continue;
                }
                return if (code == win32.ERROR_ACCESS_DENIED) error.AccessDenied else error.FileBusy;
            },
            else => return error.UpdateFailed,
        }
    }
}

// Stage everything on the destination volume. Windows allows renaming a
// running executable but not overwriting it. Restore both paths on failure.
fn installWindowsRuntime(io: std.Io, a: std.mem.Allocator, stage: []const u8, extracted: []const u8, runtime: []const u8, exe: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ "pi-sdk.mjs", "ts-host.mjs", "zpi-plugin-host.mjs" }) |name| {
        const host = try std.fs.path.join(a, &.{ extracted, "share", "zpi", name });
        const stat = cwd.statFile(io, host, .{}) catch |err| return updateError(err);
        if (stat.kind != .file) return error.UpdateFailed;
    }
    const source = try std.fs.path.join(a, &.{ extracted, "bin", "zpi.exe" });
    const staged = try std.fs.path.join(a, &.{ stage, "new.exe" });
    const previous = try std.fs.path.join(a, &.{ stage, "previous" });
    const backup = try a.print("{s}.old", .{exe});
    try cwd.copyFile(source, cwd, staged, io, .{});
    const replacing = try moveIfPresent(io, a, runtime, previous, false);
    errdefer if (replacing) renamePath(io, a, previous, runtime, false) catch {};
    try renamePath(io, a, extracted, runtime, false);
    errdefer renamePath(io, a, runtime, extracted, false) catch {};
    const had_exe = try moveIfPresent(io, a, exe, backup, true);
    errdefer if (had_exe) renamePath(io, a, backup, exe, true) catch {};
    try renamePath(io, a, staged, exe, true);
}

fn moveIfPresent(io: std.Io, a: std.mem.Allocator, source: []const u8, dest: []const u8, replace_existing: bool) !bool {
    renamePath(io, a, source, dest, replace_existing) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

test "Windows runtime switch rejects incomplete installs and rolls back a failed EXE swap" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const stage = try std.fs.path.join(a, &.{ root, "stage" });
    const extracted = try std.fs.path.join(a, &.{ stage, "candidate" });
    const runtime = try std.fs.path.join(a, &.{ root, "runtime" });
    const exe = try std.fs.path.join(a, &.{ root, "zpi-nightly.exe" });
    try tmp.dir.createDirPath(io, "stage/candidate/bin");
    try tmp.dir.createDirPath(io, "stage/candidate/share/zpi");
    try tmp.dir.createDirPath(io, "runtime");
    try tmp.dir.writeFile(io, .{ .sub_path = "runtime/original", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zpi-nightly.exe", .data = "before" });
    try tmp.dir.writeFile(io, .{ .sub_path = "stage/candidate/bin/zpi.exe", .data = "after" });
    try std.testing.expectError(error.UpdateFailed, installWindowsRuntime(io, a, stage, extracted, runtime, exe));
    for ([_][]const u8{ "pi-sdk.mjs", "ts-host.mjs", "zpi-plugin-host.mjs" }) |name| {
        const path = try std.fs.path.join(a, &.{ "stage/candidate/share/zpi", name });
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "host" });
    }
    // A directory cannot be overwritten with the backup executable.
    try tmp.dir.createDirPath(io, "zpi-nightly.exe.old");
    if (installWindowsRuntime(io, a, stage, extracted, runtime, exe)) |_| {
        return error.ExpectedSwapFailure;
    } else |_| {}
    try tmp.dir.access(io, "runtime/original", .{});
    try std.testing.expectEqualStrings("before", try tmp.dir.readFileAlloc(io, "zpi-nightly.exe", a, .limited(100)));
    try tmp.dir.deleteDir(io, "zpi-nightly.exe.old");
    try tmp.dir.deleteFile(io, "stage/new.exe");
    try installWindowsRuntime(io, a, stage, extracted, runtime, exe);
    try tmp.dir.access(io, "runtime/share/zpi/zpi-plugin-host.mjs", .{});
    try std.testing.expectEqualStrings("after", try tmp.dir.readFileAlloc(io, "zpi-nightly.exe", a, .limited(100)));
    try std.testing.expectEqualStrings("before", try tmp.dir.readFileAlloc(io, "zpi-nightly.exe.old", a, .limited(100)));

    // A second consecutive update cleanly replaces an existing `.old` backup file.
    const stage2 = try std.fs.path.join(a, &.{ root, "stage2" });
    const extracted2 = try std.fs.path.join(a, &.{ stage2, "candidate" });
    try tmp.dir.createDirPath(io, "stage2/candidate/bin");
    try tmp.dir.createDirPath(io, "stage2/candidate/share/zpi");
    try tmp.dir.writeFile(io, .{ .sub_path = "stage2/candidate/bin/zpi.exe", .data = "after2" });
    for ([_][]const u8{ "pi-sdk.mjs", "ts-host.mjs", "zpi-plugin-host.mjs" }) |name| {
        const path = try std.fs.path.join(a, &.{ "stage2/candidate/share/zpi", name });
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "host2" });
    }
    try installWindowsRuntime(io, a, stage2, extracted2, runtime, exe);
    try std.testing.expectEqualStrings("host2", try tmp.dir.readFileAlloc(io, "runtime/share/zpi/zpi-plugin-host.mjs", a, .limited(100)));
    try std.testing.expectEqualStrings("after2", try tmp.dir.readFileAlloc(io, "zpi-nightly.exe", a, .limited(100)));
    try std.testing.expectEqualStrings("after", try tmp.dir.readFileAlloc(io, "zpi-nightly.exe.old", a, .limited(100)));
}

test "nightly discovery requires the rolling prerelease" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const name = "\"name\":\"Zpi Nightly v0.6.6-nightly.20261229.1.g123456789abc\"";
    try std.testing.expectEqualStrings("0.6.6-nightly.20261229.1.g123456789abc", try nightlyVersion(a, "{" ++ name ++ ",\"prerelease\":true,\"tag_name\":\"nightly\",\"assets\":[]}"));
    try std.testing.expectError(error.UpdateFailed, nightlyVersion(a, "{" ++ name ++ ",\"prerelease\":false,\"tag_name\":\"nightly\"}"));
    try std.testing.expectError(error.UpdateFailed, nightlyVersion(a, "{}"));
    try std.testing.expectError(error.UpdateFailed, nightlyVersion(a, "{"));
    try std.testing.expectError(error.InvalidUpdateVersion, nightlyVersion(a, "{\"name\":\"Zpi Nightly v1.2.3-nightly.foo\",\"prerelease\":true,\"tag_name\":\"nightly\"}"));
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, nightlyVersion(failing.allocator(), "{" ++ name ++ ",\"prerelease\":true,\"tag_name\":\"nightly\"}"));
    try std.testing.expectEqual(error.Canceled, updateError(error.Canceled));
}

test "parseChecksumFile and normalizeVersion validate release metadata strictly" {
    try std.testing.expectEqualStrings("0.3.4", try normalizeVersion("v0.3.4"));
    try std.testing.expectEqualStrings("0.3.4-rc.1", try normalizeVersion("0.3.4-rc.1"));
    try std.testing.expectError(error.InvalidUpdateVersion, normalizeVersion("not-a-version"));

    for ([_][]const u8{
        "1.2.3-nightly.foo",
        "1.2.3-nightly.2026122.1.g123456789abc",
        "1.2.3-nightly.20261229.0.g123456789abc",
        "1.2.3-nightly.20261229.1.g1234567",
        "1.2.3-nightly.20261229.1.g123456789ABC",
        "1.2.3-nightly.20261229.1.g123456789abc+extra",
        "1.2.3-pr.0.1.g123456789abc",
        "1.2.3-nightly.20261229.123456789012345678901234567890123456789.g123456789abc",
    }) |bad| try std.testing.expectError(error.InvalidUpdateVersion, normalizeVersion(bad));

    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    const valid = hash ++ "  zpi-0.3.4-macos-arm64.tar.gz\n";
    try std.testing.expectEqualStrings(hash, try parseChecksumFile(valid, "zpi-0.3.4-macos-arm64.tar.gz"));
    try std.testing.expectError(error.UpdateChecksumMismatch, parseChecksumFile(valid, "other.tar.gz"));
    try std.testing.expectError(error.UpdateChecksumMismatch, parseChecksumFile("short  zpi-0.3.4-macos-arm64.tar.gz", "zpi-0.3.4-macos-arm64.tar.gz"));
}

test "parseArgs parses update flags cleanly" {
    const o1 = try parseArgs(&.{ "--check", "--plugins" });
    try std.testing.expect(o1.check_only and o1.include_plugins and !o1.only_plugins);
    const o2 = try parseArgs(&.{"--only-plugins"});
    try std.testing.expect(o2.only_plugins and o2.include_plugins);
    const o3 = try parseArgs(&.{ "--version", "v0.3.4" });
    try std.testing.expectEqualStrings("v0.3.4", o3.version_override.?);
    try std.testing.expectError(error.InvalidUpdateArguments, parseArgs(&.{"--bogus"}));
}

test "releasePlatformFor preserves Linux headless variant during self-updates" {
    try std.testing.expectEqualStrings("linux-x64-gnu", try releasePlatformFor(.linux, .x86_64, .gnu, true));
    try std.testing.expectEqualStrings("linux-x64-gnu-headless", try releasePlatformFor(.linux, .x86_64, .gnu, false));
    try std.testing.expectEqualStrings("linux-arm64-musl", try releasePlatformFor(.linux, .aarch64, .musl, true));
    try std.testing.expectEqualStrings("linux-arm64-musl-headless", try releasePlatformFor(.linux, .aarch64, .musl, false));
    try std.testing.expectEqualStrings("macos-arm64", try releasePlatformFor(.macos, .aarch64, .none, true));
    try std.testing.expectEqualStrings("macos-arm64", try releasePlatformFor(.macos, .aarch64, .none, false));
    try std.testing.expectEqualStrings("windows-x64", try releasePlatformFor(.windows, .x86_64, .gnu, true));
}
