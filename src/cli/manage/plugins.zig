//! Plugin and app-plugin management subcommands (`zpi plugin ...`, `zpi web`).
const std = @import("std");
const mcp_config = @import("mcp_config");
const plugin_manifest = @import("plugin_manifest");
const plugin_install = @import("../plugin_install.zig");
const build_options = @import("build_options");
const manage = @import("../manage.zig");

pub fn runPlugin(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    if (args.len > 0 and std.mem.eql(u8, args[0], "run")) {
        if (args.len < 2 or std.mem.eql(u8, args[1], "--help") or std.mem.eql(u8, args[1], "-h")) {
            try writer.writeAll(plugin_help);
            return;
        }
        const plugin_id = args[1];
        if (plugin_id.len == 0 or plugin_id[0] == '-') return error.InvalidPluginArguments;
        return runAppPlugin(io, a, launch_cwd, env, plugin_id, args[2..], writer);
    }
    if (manage.hasHelpFlag(args)) {
        try writer.writeAll(plugin_help);
        return;
    }
    if (args.len == 0 or std.mem.eql(u8, args[0], "list")) {
        if (args.len > 1) return error.InvalidPluginArguments;
        const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
        const root = try manage.readJsonObjectOrEmpty(a, io, path);
        const list_val = root.get("plugins");
        if (list_val == null or list_val.? != .array or list_val.?.array.items.len == 0) {
            try writer.writeAll("No plugins configured. Add one with: " ++ build_options.command ++ " plugin add <path> or scaffold with: " ++ build_options.command ++ " plugin init <dir>\n");
            return;
        }
        try writer.print("Configured plugins ({s}):\n", .{path});
        for (list_val.?.array.items) |item| {
            if (item != .string) continue;
            if (plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), item.string)) |m| {
                const kind_suffix = if (m.kind == .app) "  kind=app" else "";
                const rt_suffix = if (m.runtime == .executable) "  runtime=executable" else "";
                try writer.print("  {s}  v{s}  ({s})  entry={s}{s}{s}\n", .{ m.id, m.version, m.canonicalStoragePath(), std.fs.path.basename(m.entry), kind_suffix, rt_suffix });
            } else |err| {
                try writer.print("  <invalid: {s}>  {s}\n", .{ @errorName(err), item.string });
            }
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "add")) {
        if (args.len != 2 or args[1].len == 0 or args[1][0] == '-') return error.InvalidPluginArguments;
        const manifest = try plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), args[1]);
        const stored_path = manifest.canonicalStoragePath();
        const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
        var root = try manage.readJsonObjectOrEmpty(a, io, path);

        var next = std.json.Array.init(a);
        var updated = false;
        if (root.get("plugins")) |existing| {
            if (existing != .array) return error.InvalidSettings;
            for (existing.array.items) |item| {
                if (item != .string) continue;
                const same_path = std.mem.eql(u8, item.string, stored_path) or
                    std.mem.eql(u8, item.string, manifest.directory) or
                    std.mem.eql(u8, item.string, manifest.manifest_path);
                const same_id = if (plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), item.string)) |prior|
                    std.mem.eql(u8, prior.id, manifest.id)
                else |_|
                    false;
                if (same_path or same_id) {
                    if (!updated) {
                        try next.append(.{ .string = stored_path });
                        updated = true;
                    }
                } else {
                    try next.append(item);
                }
            }
        }
        if (!updated) {
            if (next.items.len >= plugin_manifest.max_plugins) return error.TooManyPlugins;
            try next.append(.{ .string = stored_path });
        }
        try root.put(a, "plugins", .{ .array = next });
        try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
        try writer.print("{s} plugin '{s}' v{s} ({s}) in {s}\n", .{
            if (updated) "Updated" else "Added",
            manifest.id,
            manifest.version,
            stored_path,
            path,
        });
        return;
    }
    if (std.mem.eql(u8, args[0], "install")) {
        if (args.len < 2 or args[1].len == 0 or args[1][0] == '-') return error.InvalidPluginArguments;
        const raw_source = args[1];
        var subdir_override: ?[]const u8 = null;
        var ref_override: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--subdir")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                subdir_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--subdir=")) {
                subdir_override = arg["--subdir=".len..];
            } else if (std.mem.eql(u8, arg, "--ref")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                ref_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--ref=")) {
                ref_override = arg["--ref=".len..];
            } else return error.InvalidPluginArguments;
        }
        const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        const installed = try plugin_install.install(a, io, launch_cwd, env, dir, raw_source, subdir_override, ref_override);
        const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
        var root = try manage.readJsonObjectOrEmpty(a, io, path);

        var next = std.json.Array.init(a);
        var updated = false;
        if (root.get("plugins")) |existing| {
            if (existing != .array) return error.InvalidSettings;
            for (existing.array.items) |item| {
                if (item != .string) continue;
                const same_path = std.mem.eql(u8, item.string, installed.stored_path) or
                    std.mem.eql(u8, item.string, installed.installed_dir);
                const same_id = if (plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), item.string)) |prior|
                    std.mem.eql(u8, prior.id, installed.id)
                else |_|
                    false;
                if (same_path or same_id) {
                    if (!updated) {
                        try next.append(.{ .string = installed.stored_path });
                        updated = true;
                    }
                } else {
                    try next.append(item);
                }
            }
        }
        if (!updated) {
            if (next.items.len >= plugin_manifest.max_plugins) return error.TooManyPlugins;
            try next.append(.{ .string = installed.stored_path });
        }
        try root.put(a, "plugins", .{ .array = next });
        try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
        try writer.print("Installed plugin '{s}' v{s} to {s} (registered in {s})\n", .{
            installed.id,
            installed.version,
            installed.stored_path,
            path,
        });
        if (installed.kind == .app) {
            if (std.mem.eql(u8, installed.id, "web")) {
                try writer.writeAll("Launch with: " ++ build_options.command ++ " web --workspace .\n");
            } else {
                try writer.print("Launch with: " ++ build_options.command ++ " plugin run {s}\n", .{installed.id});
            }
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "update")) {
        if (args.len > 2) return error.InvalidPluginArguments;
        const target_id: ?[]const u8 = if (args.len == 2) blk: {
            if (args[1].len == 0 or args[1][0] == '-') return error.InvalidPluginArguments;
            break :blk args[1];
        } else null;
        const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        const outcome = try plugin_install.updateManagedPlugins(a, io, launch_cwd, env, dir, target_id, writer);
        if (outcome.updated + outcome.skipped + outcome.failed > 0) {
            try writer.print("Plugin update complete: {d} updated, {d} skipped, {d} failed\n", .{ outcome.updated, outcome.skipped, outcome.failed });
        }
        if (outcome.failed > 0) return error.PluginInstallFailed;
        return;
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (args.len < 2 or args.len > 3 or args[1].len == 0 or args[1][0] == '-') return error.InvalidPluginArguments;
        const purge = if (args.len == 3) blk: {
            if (!std.mem.eql(u8, args[2], "--purge")) return error.InvalidPluginArguments;
            break :blk true;
        } else false;
        const needle = args[1];
        const expanded_needle = if (std.mem.eql(u8, needle, "~") or std.mem.startsWith(u8, needle, "~/") or std.mem.startsWith(u8, needle, "~\\")) blk: {
            if (@import("platform").env.homeDir(env)) |home| {
                break :blk if (needle.len == 1) home else try std.fs.path.join(a, &.{ home, needle[2..] });
            }
            break :blk needle;
        } else needle;
        const resolved_needle = std.Io.Dir.cwd().realPathFileAlloc(io, expanded_needle, a) catch null;
        const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        const managed_root = try std.fs.path.join(a, &.{ dir, "plugins" });
        const managed_root_real = std.Io.Dir.cwd().realPathFileAlloc(io, managed_root, a) catch managed_root;
        const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
        var root = try manage.readJsonObjectOrEmpty(a, io, path);
        const existing = root.get("plugins") orelse return error.PluginNotFound;
        if (existing != .array) return error.InvalidSettings;

        var next = std.json.Array.init(a);
        var removed = false;
        var purge_dirs: std.ArrayList([]const u8) = .empty;
        for (existing.array.items) |item| {
            if (item != .string) continue;
            var matches = std.mem.eql(u8, item.string, needle);
            var matched_dir: ?[]const u8 = null;
            if (!matches and resolved_needle != null) {
                matches = std.mem.eql(u8, item.string, resolved_needle.?);
            }
            if (plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), item.string)) |m| {
                if (std.mem.eql(u8, m.id, needle) or
                    (resolved_needle != null and (std.mem.eql(u8, m.directory, resolved_needle.?) or
                        std.mem.eql(u8, m.manifest_path, resolved_needle.?))))
                {
                    matches = true;
                }
                if (matches) matched_dir = m.directory;
            } else |_| {}
            if (matches) {
                removed = true;
                if (purge) {
                    const candidate = matched_dir orelse item.string;
                    if (std.mem.startsWith(u8, candidate, managed_root_real) and candidate.len > managed_root_real.len and candidate[managed_root_real.len] == '/') {
                        try purge_dirs.append(a, candidate);
                    }
                }
            } else {
                try next.append(item);
            }
        }
        if (!removed) return error.PluginNotFound;
        try root.put(a, "plugins", .{ .array = next });
        try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
        for (purge_dirs.items) |pdir| {
            std.Io.Dir.cwd().deleteTree(io, pdir) catch {};
        }
        try writer.print("Removed plugin '{s}' from {s}\n", .{ needle, path });
        return;
    }
    if (std.mem.eql(u8, args[0], "init")) {
        if (args.len < 2) return error.InvalidPluginArguments;
        const target_dir_raw = args[1];
        if (target_dir_raw.len == 0 or target_dir_raw[0] == '-') return error.InvalidPluginArguments;
        var id_override: ?[]const u8 = null;
        var use_ts = false;
        var use_zig = false;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--ts")) {
                use_ts = true;
            } else if (std.mem.eql(u8, arg, "--zig")) {
                use_zig = true;
            } else if (std.mem.eql(u8, arg, "--id")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                id_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--id=")) {
                id_override = arg["--id=".len..];
            } else return error.InvalidPluginArguments;
        }
        if (use_ts and use_zig) return error.InvalidPluginArguments;
        const target_dir = try std.fs.path.resolveAlloc(a, &.{ launch_cwd, target_dir_raw });
        const raw_base = std.fs.path.basename(target_dir);
        const plugin_id = id_override orelse try sanitizePluginId(a, raw_base);
        if (!plugin_manifest.validName(plugin_id)) return error.InvalidPluginManifest;

        try std.Io.Dir.cwd().createDirPath(io, target_dir);
        if (use_zig) {
            const src_dir = try std.fs.path.join(a, &.{ target_dir, "src" });
            try std.Io.Dir.cwd().createDirPath(io, src_dir);
            const manifest_path = try std.fs.path.join(a, &.{ target_dir, "zpi-plugin.json" });
            const build_path = try std.fs.path.join(a, &.{ target_dir, "build.zig" });
            const main_path = try std.fs.path.join(a, &.{ src_dir, "main.zig" });
            const manifest_json = try std.fmt.allocPrint(
                a,
                "{{\n  \"manifestVersion\": 1,\n  \"apiMajor\": 1,\n  \"id\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"runtime\": \"executable\",\n  \"entry\": \"./zig-out/bin/{s}\"\n}}\n",
                .{ plugin_id, plugin_id },
            );
            const build_zig = try std.fmt.allocPrint(a, zig_plugin_build_template, .{plugin_id});
            const main_zig = try std.fmt.allocPrint(a, zig_plugin_main_template, .{ plugin_id, plugin_id, plugin_id, plugin_id });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = manifest_json });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = build_path, .data = build_zig });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = main_path, .data = main_zig });
            try writer.print("Initialized Zig executable Zpi plugin '{s}' in {s}\nNext:\n  cd {s} && zig build\n  " ++ build_options.command ++ " plugin add {s}\n", .{ plugin_id, target_dir, target_dir, target_dir });
            return;
        }
        const entry_name = if (use_ts) "plugin.mts" else "plugin.mjs";
        const manifest_path = try std.fs.path.join(a, &.{ target_dir, "zpi-plugin.json" });
        const entry_path = try std.fs.path.join(a, &.{ target_dir, entry_name });

        const manifest_json = try std.fmt.allocPrint(
            a,
            "{{\n  \"manifestVersion\": 1,\n  \"apiMajor\": 1,\n  \"id\": \"{s}\",\n  \"version\": \"0.1.0\",\n  \"entry\": \"./{s}\"\n}}\n",
            .{ plugin_id, entry_name },
        );
        const entry_src = if (use_ts)
            try std.fmt.allocPrint(a,
                \\import type {{ PluginApi }} from './zpi-plugin.d.ts';
                \\
                \\export default function setup(api: PluginApi): void {{
                \\  api.tool<{{ message?: string }}>({{
                \\    name: 'ping',
                \\    description: 'Example tool from {s}',
                \\    parameters: {{
                \\      type: 'object',
                \\      properties: {{ message: {{ type: 'string' }} }},
                \\      additionalProperties: false,
                \\    }},
                \\    run: ({{ message }}) => ({{
                \\      text: `${{message ?? 'pong'}} (from {s})`,
                \\    }}),
                \\  }});
                \\
                \\  api.command({{
                \\    name: 'status',
                \\    description: 'Show status for {s}',
                \\    run: (args) => ({{ text: `{s} ready${{args ? `: ${{args}}` : ''}}` }}),
                \\  }});
                \\}}
                \\
            , .{ plugin_id, plugin_id, plugin_id, plugin_id })
        else
            try std.fmt.allocPrint(a,
                \\export default function setup(api) {{
                \\  api.tool({{
                \\    name: 'ping',
                \\    description: 'Example tool from {s}',
                \\    parameters: {{
                \\      type: 'object',
                \\      properties: {{ message: {{ type: 'string' }} }},
                \\      additionalProperties: false,
                \\    }},
                \\    run: ({{ message }}) => ({{
                \\      text: `${{message ?? 'pong'}} (from {s})`,
                \\    }}),
                \\  }});
                \\
                \\  api.command({{
                \\    name: 'status',
                \\    description: 'Show status for {s}',
                \\    run: (args) => ({{ text: `{s} ready${{args ? `: ${{args}}` : ''}}` }}),
                \\  }});
                \\}}
                \\
            , .{ plugin_id, plugin_id, plugin_id, plugin_id });

        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = manifest_path, .data = manifest_json });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = entry_path, .data = entry_src });
        if (use_ts) {
            const dts_path = try std.fs.path.join(a, &.{ target_dir, "zpi-plugin.d.ts" });
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dts_path, .data = plugin_dts_template });
        }
        try writer.print("Initialized Zpi plugin '{s}' in {s} (entry: {s})\nNext: " ++ build_options.command ++ " plugin add {s}\n", .{ plugin_id, target_dir, entry_name, target_dir });
        return;
    }
    return error.InvalidPluginArguments;
}

fn sanitizePluginId(a: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (raw) |ch| {
        const lower = std.ascii.toLower(ch);
        if (out.items.len == 0) {
            if (std.ascii.isLower(lower)) try out.append(a, lower);
        } else if (std.ascii.isLower(lower) or std.ascii.isDigit(lower) or lower == '-') {
            try out.append(a, lower);
        } else if (lower == '_' or lower == ' ' or lower == '.') {
            if (out.items[out.items.len - 1] != '-') try out.append(a, '-');
        }
        if (out.items.len >= 24) break;
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == '-') {
        _ = out.pop();
    }
    if (out.items.len == 0) return a.dupe(u8, "my-plugin");
    return out.toOwnedSlice(a);
}

pub fn resolveAppPlugin(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    plugin_id: []const u8,
) !?plugin_manifest.Manifest {
    const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
    const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
    const root = try manage.readJsonObjectOrEmpty(a, io, path);
    if (root.get("plugins")) |list_val| {
        if (list_val == .array) {
            for (list_val.array.items) |item| {
                if (item != .string) continue;
                const m = plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), item.string) catch continue;
                if (std.mem.eql(u8, m.id, plugin_id)) return m;
            }
        }
    }
    const managed = try std.fs.path.join(a, &.{ dir, "plugins", plugin_id });
    if (plugin_manifest.loadWithHome(a, io, launch_cwd, @import("platform").env.homeDir(env), managed)) |m| {
        if (std.mem.eql(u8, m.id, plugin_id)) return m;
    } else |_| {}
    return null;
}

pub fn buildAppPluginArgv(
    a: std.mem.Allocator,
    manifest: plugin_manifest.Manifest,
    self_exe: ?[]const u8,
    pass_args: []const [:0]const u8,
) ![]const []const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    switch (manifest.runtime) {
        .executable => try argv.append(a, manifest.entry),
        .node => {
            try argv.append(a, "node");
            try argv.append(a, manifest.entry);
        },
    }
    if (std.mem.eql(u8, manifest.id, "web")) {
        var has_binary = false;
        var has_help = false;
        for (pass_args) |arg| {
            if (std.mem.eql(u8, arg, "--binary") or std.mem.startsWith(u8, arg, "--binary=")) has_binary = true;
            if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) has_help = true;
        }
        if (!has_binary and !has_help) {
            if (self_exe) |exe| {
                try argv.append(a, "--binary");
                try argv.append(a, exe);
            }
        }
    }
    for (pass_args) |arg| try argv.append(a, arg);
    return argv.items;
}

pub fn runAppPlugin(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    plugin_id: []const u8,
    pass_args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    const manifest = (try resolveAppPlugin(io, a, launch_cwd, env, plugin_id)) orelse {
        if (std.mem.eql(u8, plugin_id, "web")) {
            if (manage.hasHelpFlag(pass_args)) {
                try writer.writeAll(web_help);
                return;
            }
            return error.WebPluginNotInstalled;
        }
        return error.PluginNotFound;
    };
    if (manifest.kind != .app) return error.PluginNotApp;
    const self_exe = std.process.executablePathAlloc(io, a) catch null;
    const argv = try buildAppPluginArgv(a, manifest, self_exe, pass_args);
    try writer.flush();
    if (@import("builtin").os.tag != .windows) {
        return std.process.replace(io, .{
            .argv = argv,
            .environ_map = env,
        });
    }
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| if (code != 0) std.process.exit(code),
        else => std.process.exit(1),
    }
}

pub fn runWeb(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    return runAppPlugin(io, a, launch_cwd, env, "web", args, writer);
}

const plugin_help = manage.formatHelp(
    \\Usage:
    \\  {[cmd]s} plugin list
    \\  {[cmd]s} plugin add <path-or-manifest>
    \\  {[cmd]s} plugin install <github-url-or-local> [--subdir PATH] [--ref REF]
    \\  {[cmd]s} plugin update [id]
    \\  {[cmd]s} plugin remove <id-or-path> [--purge]
    \\  {[cmd]s} plugin run <id> [args...]
    \\  {[cmd]s} plugin init <dir> [--id NAME] [--ts | --zig]
    \\
    \\Examples:
    \\  {[cmd]s} plugin install syuchua/zpi-plugins/plugins/memory
    \\  {[cmd]s} plugin install syuchua/zpi-plugins/plugins/web
    \\  {[cmd]s} plugin install https://github.com/syuchua/zpi-plugins/tree/main/plugins/lsp
    \\  {[cmd]s} plugin update
    \\  {[cmd]s} plugin init ./my-zig-plugin --zig
    \\
    \\Plugins are installed under ~/.zpi/{[profile]s}/plugins/<id>, stored in ~/.zpi/{[profile]s}/settings.json ("plugins"),
    \\and run as isolated worker processes (default) or standalone app plugins (`kind: "app"`, e.g. `{[cmd]s} web`).
    \\
);

const web_help = manage.formatHelp(
    \\Usage:
    \\  {[cmd]s} web [--workspace DIR] [--edit] [--provider ID] [--model ID] [--endpoint URL]
    \\  {[cmd]s} web --export-extension DIR [--wasm PATH]
    \\
    \\The Zpi Web UI is an optional pure-Zig plugin (zero Node.js required).
    \\Install it with:
    \\  {[cmd]s} plugin install syuchua/zpi-plugins/plugins/web
    \\
);

const zig_plugin_build_template =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {{
    \\    const target = b.standardTargetOptions(.{{}});
    \\    const optimize = b.standardOptimizeOption(.{{}});
    \\    const exe = b.addExecutable(.{{
    \\        .name = "{s}",
    \\        .root_module = b.createModule(.{{
    \\            .root_source_file = b.path("src/main.zig"),
    \\            .target = target,
    \\            .optimize = optimize,
    \\        }}),
    \\    }});
    \\    b.installArtifact(exe);
    \\}}
    \\
;

const zig_plugin_main_template =
    \\const std = @import("std");
    \\
    \\const caps = [_][]const u8{{ "tools", "commands", "session_hooks", "cancel", "progress" }};
    \\
    \\fn writeLine(io: std.Io, a: std.mem.Allocator, value: anytype) !void {{
    \\    const json = try std.json.Stringify.valueAlloc(a, value, .{{}});
    \\    defer a.free(json);
    \\    const line = try std.fmt.allocPrint(a, "{{s}}\n", .{{json}});
    \\    defer a.free(line);
    \\    try std.Io.File.stdout().writeStreamingAll(io, line);
    \\}}
    \\
    \\pub fn main(init: std.process.Init) !void {{
    \\    const a = init.gpa;
    \\    const io = init.io;
    \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
    \\    if (args.len != 3 or !std.mem.eql(u8, args[1], "--worker")) return error.InvalidArguments;
    \\    const plugin_id = args[2];
    \\
    \\    try writeLine(io, a, .{{
    \\        .type = "hello",
    \\        .protocolMajor = 1,
    \\        .protocolMinor = 0,
    \\        .pluginId = plugin_id,
    \\        .pluginApiMajor = 1,
    \\        .capabilities = caps,
    \\        .requires = caps,
    \\    }});
    \\
    \\    var in_buf: [16 * 1024]u8 = undefined;
    \\    var reader = std.Io.File.stdin().readerStreaming(io, &in_buf);
    \\
    \\    // Expect hello_ok
    \\    const ack_line = (try reader.interface.takeDelimiter('\n')) orelse return;
    \\    const ack = try std.json.parseFromSlice(std.json.Value, a, ack_line, .{{}});
    \\    defer ack.deinit();
    \\
    \\    while (try reader.interface.takeDelimiter('\n')) |raw_line| {{
    \\        if (raw_line.len == 0) continue;
    \\        var arena = std.heap.ArenaAllocator.init(a);
    \\        defer arena.deinit();
    \\        const aa = arena.allocator();
    \\        const parsed = std.json.parseFromSliceLeaky(std.json.Value, aa, raw_line, .{{}}) catch continue;
    \\        if (parsed != .object) continue;
    \\        const msg_type = parsed.object.get("type") orelse continue;
    \\        if (msg_type != .string or !std.mem.eql(u8, msg_type.string, "request")) continue;
    \\        const id_val = parsed.object.get("id") orelse continue;
    \\        if (id_val != .integer) continue;
    \\        const op_val = parsed.object.get("op") orelse continue;
    \\        if (op_val != .string) continue;
    \\        const op = op_val.string;
    \\
    \\        if (std.mem.eql(u8, op, "setup")) {{
    \\            try writeLine(io, aa, .{{
    \\                .type = "response",
    \\                .id = id_val.integer,
    \\                .ok = true,
    \\                .result = .{{
    \\                    .tools = .{{
    \\                        .{{
    \\                            .name = "ping",
    \\                            .description = "Example Zig worker tool from {s}",
    \\                            .parameters = .{{
    \\                                .type = "object",
    \\                                .properties = .{{
    \\                                    .message = .{{ .type = "string" }},
    \\                                }},
    \\                                .additionalProperties = false,
    \\                            }},
    \\                        }},
    \\                    }},
    \\                    .commands = .{{
    \\                        .{{
    \\                            .name = "status",
    \\                            .description = "Show status for {s}",
    \\                        }},
    \\                    }},
    \\                    .hooks = [_][]const u8{{}},
    \\                }},
    \\            }});
    \\        }} else if (std.mem.eql(u8, op, "tool_execute")) {{
    \\            var msg: []const u8 = "pong";
    \\            if (parsed.object.get("payload")) |pl| {{
    \\                if (pl == .object) {{
    \\                    if (pl.object.get("arguments")) |tool_args| {{
    \\                        if (tool_args == .object) {{
    \\                            if (tool_args.object.get("message")) |m| {{
    \\                                if (m == .string and m.string.len > 0) msg = m.string;
    \\                            }}
    \\                        }}
    \\                    }}
    \\                }}
    \\            }}
    \\            const text = try std.fmt.allocPrint(aa, "{{s}} (from {s})", .{{msg}});
    \\            try writeLine(io, aa, .{{ .type = "response", .id = id_val.integer, .ok = true, .result = .{{ .text = text }} }});
    \\        }} else if (std.mem.eql(u8, op, "command_execute")) {{
    \\            try writeLine(io, aa, .{{ .type = "response", .id = id_val.integer, .ok = true, .result = .{{ .text = "{s} ready" }} }});
    \\        }} else if (std.mem.eql(u8, op, "dispose")) {{
    \\            try writeLine(io, aa, .{{ .type = "response", .id = id_val.integer, .ok = true, .result = null }});
    \\            return;
    \\        }} else {{
    \\            try writeLine(io, aa, .{{ .type = "response", .id = id_val.integer, .ok = true, .result = null }});
    \\        }}
    \\    }}
    \\}}
    \\
;

const plugin_dts_template =
    \\export type JsonValue = null | boolean | number | string | JsonValue[] | { [key: string]: JsonValue };
    \\export type JsonSchema = { [key: string]: JsonValue };
    \\export type SessionReason = 'startup' | 'new' | 'resume' | 'exit';
    \\export interface SessionView { readonly id: string; readonly cwd: string; }
    \\export interface SessionContext { readonly session: SessionView; }
    \\export interface OperationContext extends SessionContext { readonly signal: AbortSignal; progress(text: string): void; }
    \\export interface ToolResult { text: string; details?: JsonValue; }
    \\export interface CommandResult { text: string; }
    \\export interface ToolDefinition<Args extends Record<string, JsonValue> = Record<string, JsonValue>> {
    \\  name: string;
    \\  description: string;
    \\  parameters: JsonSchema & { type: 'object' };
    \\  run(args: Args, context: OperationContext): ToolResult | Promise<ToolResult>;
    \\}
    \\export interface CommandContext extends OperationContext {
    \\  readonly acp?: { readonly readTextFile: boolean; readonly writeTextFile: boolean; readonly terminal: boolean; readonly planUpdates: boolean };
    \\}
    \\export interface CommandDefinition {
    \\  name: string;
    \\  description: string;
    \\  run(argumentsText: string, context: CommandContext): CommandResult | Promise<CommandResult>;
    \\}
    \\export interface TurnEndEvent { readonly reason: string; readonly hasToolCalls: boolean; }
    \\export interface ToolResultEvent { readonly tool: string; readonly isError: boolean; readonly summary: string; readonly path?: string; }
    \\export interface ToolResultHookReturn { appendNote: string; }
    \\export interface ContextSnippetEvent { readonly reason: 'startup' | 'compaction' | 'new' | 'resume'; }
    \\export interface ContextSnippetHookReturn { text: string; }
    \\export interface RenderBlockEvent {
    \\  readonly kind: 'mermaid' | 'latex' | 'code';
    \\  readonly lang: string;
    \\  readonly content: string;
    \\  readonly width: number;
    \\  readonly colorMode: 'truecolor' | 'ansi256' | 'ansi16' | 'none';
    \\  readonly theme?: string;
    \\}
    \\export interface RenderBlockHookReturn { text: string; }
    \\export interface PluginApi {
    \\  tool<Args extends Record<string, JsonValue> = Record<string, JsonValue>>(definition: ToolDefinition<Args>): void;
    \\  command(definition: CommandDefinition): void;
    \\  on(event: 'session_open', handler: (event: { readonly reason: 'startup' | 'new' | 'resume' }, context: SessionContext) => void | Promise<void>): void;
    \\  on(event: 'session_close', handler: (event: { readonly reason: 'new' | 'resume' | 'exit' }, context: SessionContext) => void | Promise<void>): void;
    \\  on(event: 'turn_end', handler: (event: TurnEndEvent, context: SessionContext) => void | Promise<void>): void;
    \\  on(event: 'tool_result', handler: (event: ToolResultEvent, context: SessionContext) => void | null | ToolResultHookReturn | Promise<void | null | ToolResultHookReturn>): void;
    \\  on(event: 'context_snippet', handler: (event: ContextSnippetEvent, context: SessionContext) => void | null | ContextSnippetHookReturn | Promise<void | null | ContextSnippetHookReturn>): void;
    \\  on(event: 'render_block', handler: (event: RenderBlockEvent, context: SessionContext) => void | null | RenderBlockHookReturn | Promise<void | null | RenderBlockHookReturn>): void;
    \\  onDispose(handler: () => void | Promise<void>): void;
    \\}
    \\
;

// -----------------------------------------------------------------------------
// Unit tests

test {
    std.testing.refAllDecls(@This());
}
