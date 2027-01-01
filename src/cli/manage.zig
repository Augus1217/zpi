//! Out-of-box CLI management subcommands:
//! - `zpi auth status|login|logout|set|remove`
//! - `zpi models list|sync|set-default`
//! - `zpi mcp list|add|login|remove`
//!
//! Security invariants:
//! - Never prints credential values, access tokens, or refresh tokens to stdout or stderr.
//! - Prefers OAuth flows, `$ENV_NAME` references, or `--stdin` for credentials so secrets
//!   do not appear in shell command-line history.
//! - Writes `auth.json`, `models.json`, `models-cache.json`, `settings.json`, and `mcp.json`
//!   atomically with `0600` owner-only permissions.
const std = @import("std");
const sandbox = @import("sandbox");
const config = @import("config");
const catalog = @import("catalog");
const oauth = @import("oauth");
const settings_mod = @import("settings");
const models_json = @import("models_json");
const mcp_config = @import("mcp_config");
const manage_onboarding = @import("manage/onboarding.zig");
const manage_plugins = @import("manage/plugins.zig");
const self_update = @import("self_update.zig");
const build_options = @import("build_options");

pub fn formatHelp(comptime template: []const u8) []const u8 {
    @setEvalBranchQuota(100_000);
    const cmd = build_options.command;
    if (std.mem.indexOf(u8, template, "{[profile]s}") != null)
        return std.fmt.comptimePrint(template, .{ .cmd = cmd, .profile = build_options.agent_profile });
    return std.fmt.comptimePrint(template, .{ .cmd = cmd });
}

pub const max_file_bytes: usize = 4 * 1024 * 1024;
pub const max_secret_bytes: usize = 16 * 1024;

pub fn hasHelpFlag(args: []const [:0]const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--")) return false;
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return true;
    }
    return false;
}

pub fn runAuth(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
    stdin_override: ?[]const u8,
    writer: *std.Io.Writer,
) !void {
    if (hasHelpFlag(args)) {
        try writer.writeAll(auth_help);
        return;
    }
    if (args.len == 0 or std.mem.eql(u8, args[0], "status")) {
        var models_file: ?[]const u8 = null;
        var i: usize = if (args.len > 0) 1 else 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--models-file")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                models_file = args[i];
            } else if (std.mem.startsWith(u8, args[i], "--models-file=")) {
                models_file = args[i]["--models-file=".len..];
            } else return error.InvalidAuthArguments;
        }
        try authStatus(io, a, launch_cwd, env, models_file, writer);
        return;
    }
    if (std.mem.eql(u8, args[0], "login")) {
        if (args.len < 2) return error.InvalidAuthArguments;
        const provider = args[1];
        if (provider.len > 0 and provider[0] == '-') return error.InvalidAuthArguments;
        if (!validAuthProviderName(provider)) return error.InvalidProviderName;

        var opts: oauth.LoginOptions = .{
            .provider = provider,
            .stdin_override = stdin_override,
            .normalize_endpoint = if (catalog.findProvider(provider) != null) normalizeLoginEndpoint else null,
        };
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--manual")) {
                opts.manual = true;
            } else if (std.mem.eql(u8, arg, "--no-browser")) {
                opts.no_browser = true;
            } else if (std.mem.eql(u8, arg, "--stdin")) {
                opts.use_stdin = true;
            } else if (std.mem.eql(u8, arg, "--allow-loopback-web-fetch")) {
                opts.allow_loopback = true;
            } else if (std.mem.eql(u8, arg, "--code")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                opts.code_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--code=")) {
                opts.code_override = arg["--code=".len..];
            } else if (std.mem.eql(u8, arg, "--client-id")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                opts.client_id_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--client-id=")) {
                opts.client_id_override = arg["--client-id=".len..];
            } else if (std.mem.eql(u8, arg, "--client-secret")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                opts.client_secret_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--client-secret=")) {
                opts.client_secret_override = arg["--client-secret=".len..];
            } else if (std.mem.eql(u8, arg, "--scope")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                opts.scope_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--scope=")) {
                opts.scope_override = arg["--scope=".len..];
            } else if (std.mem.eql(u8, arg, "--url")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                opts.mcp_url = args[i];
            } else if (std.mem.startsWith(u8, arg, "--url=")) {
                opts.mcp_url = arg["--url=".len..];
            } else return error.InvalidAuthArguments;
        }

        const res = oauth.login(a, io, env, opts, writer) catch |err| {
            if (err == error.CredentialEndpointConflict) {
                try writer.print(
                    "Kept existing auth.json credential for '{s}': it is bound to a different endpoint than this login targets. Run `zpi auth logout {s}` before configuring a different endpoint.\n",
                    .{ provider, provider },
                );
                try writer.flush();
            }
            return err;
        };
        try writer.print("Logged in to '{s}' ({s}, mode 0600) in {s}\n", .{ res.provider, res.kind.label(), res.auth_path });
        return;
    }
    if (std.mem.eql(u8, args[0], "logout")) {
        if (args.len != 2) return error.InvalidAuthArguments;
        const provider = args[1];
        if (provider.len > 0 and provider[0] == '-') return error.InvalidAuthArguments;
        if (!validAuthProviderName(provider)) return error.InvalidProviderName;
        const removed = try oauth.remove(a, io, env, provider);
        if (!removed) return error.ProviderNotConfigured;
        const path = (try oauth.authFilePath(a, env)) orelse "auth.json";
        try writer.print("Logged out of '{s}' in {s}\n", .{ oauth.normalizeAuthKey(provider), path });
        return;
    }
    if (std.mem.eql(u8, args[0], "set")) {
        if (args.len < 2) return error.InvalidAuthArguments;
        const provider = args[1];
        if (provider.len > 0 and provider[0] == '-') return error.InvalidAuthArguments;
        if (!validProviderName(provider)) return error.InvalidProviderName;

        var api_key_env: ?[]const u8 = null;
        var use_stdin = false;
        var base_url: ?[]const u8 = null;
        var api_name: ?[]const u8 = null;
        var models_file: ?[]const u8 = null;

        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--api-key-env")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                api_key_env = args[i];
            } else if (std.mem.startsWith(u8, arg, "--api-key-env=")) {
                api_key_env = arg["--api-key-env=".len..];
            } else if (std.mem.eql(u8, arg, "--stdin")) {
                use_stdin = true;
            } else if (std.mem.eql(u8, arg, "--base-url")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                base_url = args[i];
            } else if (std.mem.startsWith(u8, arg, "--base-url=")) {
                base_url = arg["--base-url=".len..];
            } else if (std.mem.eql(u8, arg, "--api")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                api_name = args[i];
            } else if (std.mem.startsWith(u8, arg, "--api=")) {
                api_name = arg["--api=".len..];
            } else if (std.mem.eql(u8, arg, "--models-file")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                models_file = args[i];
            } else if (std.mem.startsWith(u8, arg, "--models-file=")) {
                models_file = arg["--models-file=".len..];
            } else return error.InvalidAuthArguments;
        }

        if (api_key_env != null and use_stdin) return error.InvalidAuthArguments;
        if (api_key_env == null and !use_stdin and base_url == null and api_name == null) {
            return error.InvalidAuthArguments;
        }

        var api_key_value: ?[]const u8 = null;
        if (api_key_env) |env_name| {
            if (!validEnvName(env_name)) return error.InvalidCredential;
            api_key_value = try a.print("${s}", .{env_name});
        } else if (use_stdin) {
            const raw_secret = if (stdin_override) |s| s else blk: {
                var buf: [4096]u8 = undefined;
                var reader = std.Io.File.stdin().readerStreaming(io, &buf);
                const data = reader.interface.allocRemaining(a, .limited(max_secret_bytes + 1)) catch |err| switch (err) {
                    error.StreamTooLong => return error.InvalidCredential,
                    else => return err,
                };
                break :blk data;
            };
            const trimmed = std.mem.trim(u8, raw_secret, " \t\r\n");
            if (trimmed.len == 0 or trimmed.len > max_secret_bytes or std.mem.indexOfAny(u8, trimmed, "\r\n") != null or !std.unicode.utf8ValidateSlice(trimmed)) {
                return error.InvalidCredential;
            }
            api_key_value = trimmed;
        }

        const normalized_base_url: ?[]const u8 = if (base_url) |u| blk: {
            if (!std.mem.startsWith(u8, u, "https://") and !std.mem.startsWith(u8, u, "http://")) return error.InvalidEndpoint;
            break :blk config.normalizeBaseUrl(a, u) catch return error.InvalidEndpoint;
        } else null;
        if (api_name) |api_str| {
            if (!validApiString(api_str)) return error.UnsupportedProviderApi;
        }

        const path = try resolveModelsFilePath(a, launch_cwd, env, models_file);
        var root = try readJsonObjectOrEmpty(a, io, path);
        const provs_gop = try root.getOrPut(a, "providers");
        if (!provs_gop.found_existing or provs_gop.value_ptr.* != .object) {
            provs_gop.value_ptr.* = .{ .object = .empty };
        }
        const entry_gop = try provs_gop.value_ptr.object.getOrPut(a, provider);
        var endpoint_changed = false;
        var existing_endpoint_raw: ?[]const u8 = null;
        if (normalized_base_url) |new_url| {
            if (entry_gop.found_existing and entry_gop.value_ptr.* == .object) {
                if (existingProviderEndpoint(&entry_gop.value_ptr.object, provider)) |old_endpoint| {
                    existing_endpoint_raw = old_endpoint;
                    endpoint_changed = !sameBaseEndpoint(a, old_endpoint, new_url);
                } else {
                    endpoint_changed = true;
                }
            }
            // Before rewriting a custom provider's baseUrl, bind any legacy
            // endpointless auth.json credential to the old endpoint so
            // config.load cannot silently migrate it to the new endpoint.
            // Never bind shared auth.json using an isolated --models-file's URL.
            if (catalog.findProvider(provider) == null) {
                if (try oauth.load(a, io, env, provider)) |stored_cred| {
                    if (stored_cred.endpoint == null) {
                        const is_default_file = isDefaultModelsFile(a, io, launch_cwd, env, path);
                        const old_norm: ?[]const u8 = if (existing_endpoint_raw) |old|
                            config.normalizeBaseUrl(a, old) catch null
                        else
                            null;
                        if (is_default_file) {
                            if (old_norm) |bind_ep| {
                                if (!std.mem.eql(u8, bind_ep, new_url)) {
                                    if (!try oauth.bindCredentialEndpoint(a, io, env, provider, bind_ep)) {
                                        return error.CredentialEndpointConflict;
                                    }
                                }
                            } else {
                                return error.CredentialEndpointConflict;
                            }
                        } else if (api_key_value == null and (old_norm == null or !std.mem.eql(u8, old_norm.?, new_url))) {
                            return error.CredentialEndpointConflict;
                        }
                    }
                }
            }
        }
        if (!entry_gop.found_existing or entry_gop.value_ptr.* != .object) {
            entry_gop.value_ptr.* = .{ .object = .empty };
        }
        if (endpoint_changed) clearEndpointBoundFields(&entry_gop.value_ptr.object);
        if (api_key_value) |k| try entry_gop.value_ptr.object.put(a, "apiKey", .{ .string = k });
        if (normalized_base_url) |u| try entry_gop.value_ptr.object.put(a, "baseUrl", .{ .string = u });
        if (api_name) |an| try entry_gop.value_ptr.object.put(a, "api", .{ .string = an });

        try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
        if (endpoint_changed and catalog.findProvider(provider) == null and isDefaultModelsFile(a, io, launch_cwd, env, path)) {
            if (catalog.replaceProviderInCache(a, io, env, provider, &.{})) |_| {} else |_| {}
        }
        if (api_key_env) |env_name| {
            try writer.print("Updated provider '{s}' credential reference (${s}) in {s}\n", .{ provider, env_name, path });
        } else if (use_stdin) {
            try writer.print("Stored provider '{s}' credential (redacted, mode 0600) in {s}\n", .{ provider, path });
        } else {
            try writer.print("Updated provider '{s}' settings in {s}\n", .{ provider, path });
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (args.len < 2) return error.InvalidAuthArguments;
        const provider = args[1];
        if (provider.len > 0 and provider[0] == '-') return error.InvalidAuthArguments;
        if (!validProviderName(provider)) return error.InvalidProviderName;
        var models_file: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--models-file")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                models_file = args[i];
            } else if (std.mem.startsWith(u8, args[i], "--models-file=")) {
                models_file = args[i]["--models-file=".len..];
            } else return error.InvalidAuthArguments;
        }
        const path = try resolveModelsFilePath(a, launch_cwd, env, models_file);
        var root = try readJsonObjectOrEmpty(a, io, path);
        const provs_ptr = root.getPtr("providers") orelse return error.ProviderNotConfigured;
        if (provs_ptr.* != .object) return error.InvalidModelsConfig;
        const entry_ptr = provs_ptr.object.getPtr(provider) orelse return error.ProviderNotConfigured;
        if (entry_ptr.* != .object) return error.InvalidModelsConfig;
        _ = entry_ptr.object.orderedRemove("apiKey");
        if (entry_ptr.object.count() == 0) _ = provs_ptr.object.orderedRemove(provider);
        try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
        try writer.print("Removed stored credential for provider '{s}' in {s}\n", .{ provider, path });
        return;
    }
    return error.InvalidAuthArguments;
}

pub fn runModels(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    if (hasHelpFlag(args)) {
        try writer.writeAll(models_help);
        return;
    }
    if (args.len == 0 or std.mem.eql(u8, args[0], "list")) {
        var models_file: ?[]const u8 = null;
        var provider_filter: ?[]const u8 = null;
        var show_all = false;
        var i: usize = if (args.len > 0) 1 else 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--models-file")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                models_file = args[i];
            } else if (std.mem.startsWith(u8, args[i], "--models-file=")) {
                models_file = args[i]["--models-file=".len..];
            } else if (std.mem.eql(u8, args[i], "--provider") or std.mem.eql(u8, args[i], "-p")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                provider_filter = args[i];
            } else if (std.mem.startsWith(u8, args[i], "--provider=")) {
                provider_filter = args[i]["--provider=".len..];
            } else if (std.mem.eql(u8, args[i], "--all")) {
                show_all = true;
            } else return error.InvalidModelsArguments;
        }

        const user_settings = settings_mod.load(a, io, launch_cwd, env) catch settings_mod.Settings{};
        const def_prov = user_settings.default_provider orelse "openai";
        const def_model = user_settings.default_model orelse if (catalog.findProvider(def_prov)) |bp| bp.default_model else "gpt-4o-mini";
        const canonical_filter = if (provider_filter) |f| catalog.normalizeProviderAlias(f) else null;

        const choices = try config.listModelsFiltered(a, io, env, models_file, .{
            .hide_builtin_models = user_settings.hide_builtin_models and !show_all,
            .include_all_builtin = show_all or !user_settings.hide_builtin_models,
            .active_provider = user_settings.default_provider,
            .active_model = user_settings.default_model,
        });
        try writer.writeAll("Available models (* = default):\n");
        for (choices) |choice| {
            if (canonical_filter) |f| {
                if (!std.mem.eql(u8, choice.provider, f) and !std.mem.eql(u8, choice.provider, provider_filter.?)) continue;
            }
            const is_default = std.mem.eql(u8, choice.provider, def_prov) and std.mem.eql(u8, choice.id, def_model);
            const ctx_label = try formatContextLabel(a, choice.context_window);
            const cost_label = try formatCostLabel(a, choice.provider, choice.cost);
            try writer.print("  {s} {s}/{s}  ({s}, ctx={s}, {s}, {s})\n", .{
                if (is_default) "*" else " ",
                choice.provider,
                choice.id,
                apiLabel(choice.api),
                ctx_label,
                cost_label,
                choice.source.label(),
            });
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "sync")) {
        var provider_filter: ?[]const u8 = null;
        var include_models_dev = true;
        var no_proxy = false;
        var models_dev_url: []const u8 = env.get("ZPI_MODELS_DEV_URL") orelse catalog.default_models_dev_url;
        var models_file: ?[]const u8 = null;
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--provider") or std.mem.eql(u8, arg, "-p")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                provider_filter = args[i];
            } else if (std.mem.startsWith(u8, arg, "--provider=")) {
                provider_filter = arg["--provider=".len..];
            } else if (std.mem.eql(u8, arg, "--no-models-dev")) {
                include_models_dev = false;
            } else if (std.mem.eql(u8, arg, "--no-proxy")) {
                no_proxy = true;
            } else if (std.mem.eql(u8, arg, "--models-dev-url")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                models_dev_url = args[i];
            } else if (std.mem.startsWith(u8, arg, "--models-dev-url=")) {
                models_dev_url = arg["--models-dev-url=".len..];
            } else if (std.mem.eql(u8, arg, "--models-file")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                models_file = args[i];
            } else if (std.mem.startsWith(u8, arg, "--models-file=")) {
                models_file = arg["--models-file=".len..];
            } else return error.InvalidModelsArguments;
        }

        const targets = try collectSyncTargets(a, io, launch_cwd, env, models_file, provider_filter);
        const report = try catalog.sync(a, io, env, .{
            .provider_filter = provider_filter,
            .include_models_dev = include_models_dev,
            .models_dev_url = models_dev_url,
            .targets = targets,
            .proxy_policy = if (no_proxy) .none else .system,
        });
        try writer.print("Synced model catalog to {s}\n", .{report.cache_path});
        try writer.print("  Native /models:  {d} model(s) across {d} provider(s)\n", .{ report.native_models, report.native_providers });
        if (include_models_dev) {
            try writer.print("  models.dev:      {d} enriched, {d} added\n", .{ report.models_dev_enriched, report.models_dev_added });
        }
        try writer.print("  Total cached:    {d} model(s)\n", .{report.total_cached});
        for (report.warnings) |w| {
            try writer.print("  warning: {s}\n", .{w});
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "set-default")) {
        if (args.len != 2) return error.InvalidModelsArguments;
        const spec = args[1];
        const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return error.InvalidModelsArguments;
        const provider = spec[0..slash];
        const model_id = spec[slash + 1 ..];
        if (!validProviderName(provider) or !config.isSafeIdentifier(model_id)) {
            return error.InvalidModelsArguments;
        }

        const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
        const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
        var root = try readJsonObjectOrEmpty(a, io, path);
        try root.put(a, "defaultProvider", .{ .string = provider });
        try root.put(a, "defaultModel", .{ .string = model_id });
        try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
        try writer.print("Default model set to {s}/{s} in {s}\n", .{ provider, model_id, path });
        return;
    }
    return error.InvalidModelsArguments;
}

/// Persist `"theme"` in `<agent-dir>/settings.json` atomically and return the written path.
pub fn saveTheme(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    theme_name: []const u8,
) ![]u8 {
    const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
    errdefer a.free(path);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var root = try readJsonObjectOrEmpty(sa, io, path);
    try root.put(sa, "theme", .{ .string = theme_name });
    try mcp_config.writeJsonPrivateAtomic(sa, io, path, .{ .object = root });
    return path;
}

/// Atomically persist an extra sandbox directory to `sandboxExtraReadPaths` or
/// `sandboxExtraWritePaths` in `<agent-dir>/settings.json` (deduplicated, <= 32 entries).
pub fn saveSandboxExtraPath(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    write_access: bool,
    canonical_dir: []const u8,
) ![]u8 {
    if (canonical_dir.len == 0 or !std.fs.path.isAbsolute(canonical_dir) or std.mem.indexOfScalar(u8, canonical_dir, 0) != null or !std.unicode.utf8ValidateSlice(canonical_dir)) {
        return error.InvalidPath;
    }
    const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
    errdefer a.free(path);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var root = try readJsonObjectOrEmpty(sa, io, path);
    const key = if (write_access) "sandboxExtraWritePaths" else "sandboxExtraReadPaths";
    var list = std.json.Array.init(sa);
    if (root.get(key)) |existing| {
        if (existing != .array) return error.InvalidSettings;
        for (existing.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, canonical_dir)) {
                return path; // Already persisted.
            }
            try list.append(item);
        }
    }
    if (list.items.len >= 32) return error.TooManySandboxPaths;
    try list.append(.{ .string = canonical_dir });
    try root.put(sa, key, .{ .array = list });
    try mcp_config.writeJsonPrivateAtomic(sa, io, path, .{ .object = root });
    return path;
}

/// Atomically remove a path from `sandboxExtraReadPaths` and/or
/// `sandboxExtraWritePaths` in `<agent-dir>/settings.json`.
pub fn removeSandboxExtraPath(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    canonical_dir: []const u8,
) !struct { settings_path: []u8, removed: bool } {
    const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
    errdefer a.free(path);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var root = try readJsonObjectOrEmpty(sa, io, path);
    var removed = false;
    for ([_][]const u8{ "sandboxExtraReadPaths", "sandboxExtraWritePaths" }) |key| {
        if (root.get(key)) |existing| {
            if (existing != .array) continue;
            var filtered = std.json.Array.init(sa);
            for (existing.array.items) |item| {
                if (item == .string and std.mem.eql(u8, item.string, canonical_dir)) {
                    removed = true;
                    continue;
                }
                try filtered.append(item);
            }
            if (removed) try root.put(sa, key, .{ .array = filtered });
        }
    }
    if (removed) {
        try mcp_config.writeJsonPrivateAtomic(sa, io, path, .{ .object = root });
    }
    return .{ .settings_path = path, .removed = removed };
}

/// Atomically persist `sandboxMode` (`off`, `workspace-write`, or `read-only`)
/// to `<agent-dir>/settings.json`.
pub fn saveSandboxMode(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    mode: sandbox.Mode,
) ![]u8 {
    const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
    defer a.free(dir);
    const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
    errdefer a.free(path);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const sa = scratch.allocator();
    var root = try readJsonObjectOrEmpty(sa, io, path);
    try root.put(sa, "sandboxMode", .{ .string = mode.name() });
    try mcp_config.writeJsonPrivateAtomic(sa, io, path, .{ .object = root });
    return path;
}

pub fn runMcp(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    if (hasHelpFlag(args)) {
        try writer.writeAll(mcp_help);
        return;
    }
    if (args.len == 0 or std.mem.eql(u8, args[0], "list")) {
        var project_cwd: []const u8 = launch_cwd;
        var trust_project = false;
        var no_mcp_config = false;
        var i: usize = if (args.len > 0) 1 else 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--trust-project-mcp")) {
                trust_project = true;
            } else if (std.mem.eql(u8, arg, "--no-mcp-config")) {
                no_mcp_config = true;
            } else if (std.mem.eql(u8, arg, "--cwd")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                project_cwd = args[i];
            } else if (std.mem.startsWith(u8, arg, "--cwd=")) {
                project_cwd = arg["--cwd=".len..];
            } else return error.InvalidMcpArguments;
        }
        const entries = try mcp_config.load(a, io, launch_cwd, project_cwd, env, trust_project, no_mcp_config);
        if (entries.len == 0) {
            try writer.writeAll("No MCP servers configured. Add one with: " ++ build_options.command ++ " mcp add <name> -- <command> [args...] or " ++ build_options.command ++ " mcp add <name> --url <url>\n");
            return;
        }
        try writer.writeAll("Configured MCP servers:\n");
        for (entries) |entry| {
            switch (entry.transport) {
                .stdio => try writer.print("  {s}  [{s}]  stdio  command={s} ({d} arg(s))\n", .{
                    entry.name,
                    @tagName(entry.source),
                    std.fs.path.basename(entry.argv[0]),
                    entry.argv.len -| 1,
                }),
                .http, .sse => {
                    const auth_key = try std.fmt.allocPrint(a, "mcp:{s}", .{entry.name});
                    const has_oauth_tok = (oauth.load(a, io, env, auth_key) catch null) != null;
                    const oauth_note: []const u8 = if (has_oauth_tok)
                        "  oauth=logged-in"
                    else if (entry.oauth)
                        "  oauth=login-required"
                    else
                        "";
                    try writer.print("  {s}  [{s}]  {s}  url={s}{s}\n", .{
                        entry.name,
                        @tagName(entry.source),
                        entry.transport.label(),
                        try config.redactEndpoint(a, entry.url),
                        oauth_note,
                    });
                },
            }
        }
        return;
    }
    if (std.mem.eql(u8, args[0], "add")) {
        if (args.len < 3) return error.InvalidMcpArguments;
        const name = args[1];
        if (name.len > 0 and name[0] == '-') return error.InvalidMcpArguments;
        if (std.mem.eql(u8, args[2], "--")) {
            if (args.len < 4) return error.InvalidMcpArguments;
            var cmd_slices = try a.alloc([]const u8, args.len - 3);
            for (args[3..], 0..) |arg, idx| cmd_slices[idx] = arg;
            const path = try mcp_config.addServer(a, io, launch_cwd, env, name, cmd_slices);
            try writer.print("Added MCP server '{s}' (stdio) to {s}\n", .{ name, path });
            return;
        }

        // Remote HTTP / SSE server: `zpi mcp add <name> --url <url> [--transport http|sse] [--header K=V]... [--oauth] ...`
        var url: ?[]const u8 = null;
        var transport: ?mcp_config.Transport = null;
        var headers: std.ArrayList(mcp_config.Header) = .empty;
        var oauth_enabled = false;
        var oauth_client_id: ?[]const u8 = null;
        var oauth_scope: ?[]const u8 = null;

        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--url")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                url = args[i];
            } else if (std.mem.startsWith(u8, arg, "--url=")) {
                url = arg["--url=".len..];
            } else if (std.mem.eql(u8, arg, "--transport")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                transport = parseRemoteTransport(args[i]) orelse return error.InvalidMcpArguments;
            } else if (std.mem.startsWith(u8, arg, "--transport=")) {
                transport = parseRemoteTransport(arg["--transport=".len..]) orelse return error.InvalidMcpArguments;
            } else if (std.mem.eql(u8, arg, "--header") or std.mem.eql(u8, arg, "-H")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                try headers.append(a, try parseHeaderPair(args[i]));
            } else if (std.mem.startsWith(u8, arg, "--header=")) {
                try headers.append(a, try parseHeaderPair(arg["--header=".len..]));
            } else if (std.mem.eql(u8, arg, "--oauth")) {
                oauth_enabled = true;
            } else if (std.mem.eql(u8, arg, "--oauth-client-id")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                oauth_enabled = true;
                oauth_client_id = args[i];
            } else if (std.mem.startsWith(u8, arg, "--oauth-client-id=")) {
                oauth_enabled = true;
                oauth_client_id = arg["--oauth-client-id=".len..];
            } else if (std.mem.eql(u8, arg, "--oauth-scope")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                oauth_enabled = true;
                oauth_scope = args[i];
            } else if (std.mem.startsWith(u8, arg, "--oauth-scope=")) {
                oauth_enabled = true;
                oauth_scope = arg["--oauth-scope=".len..];
            } else return error.InvalidMcpArguments;
        }
        const resolved_url = url orelse return error.MissingMcpCommandSeparator;
        const resolved_transport = transport orelse if (std.mem.endsWith(u8, resolved_url, "/sse")) mcp_config.Transport.sse else mcp_config.Transport.http;
        const path = try mcp_config.addRemoteServer(a, io, launch_cwd, env, name, resolved_transport, resolved_url, headers.items, oauth_enabled, oauth_client_id, oauth_scope);
        try writer.print("Added MCP server '{s}' ({s}) to {s}\n", .{ name, resolved_transport.label(), path });
        return;
    }
    if (std.mem.eql(u8, args[0], "login")) {
        if (args.len < 2) return error.InvalidMcpArguments;
        const name = args[1];
        if (name.len > 0 and name[0] == '-') return error.InvalidMcpArguments;
        if (!mcp_config.validateServerName(name)) return error.InvalidMcpServerName;
        var project_cwd: []const u8 = launch_cwd;
        var trust_project = false;
        var manual = false;
        var no_browser = false;
        var allow_loopback = false;
        var code_override: ?[]const u8 = null;
        var client_id_override: ?[]const u8 = null;
        var scope_override: ?[]const u8 = null;
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (std.mem.eql(u8, arg, "--trust-project-mcp")) {
                trust_project = true;
            } else if (std.mem.eql(u8, arg, "--cwd")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                project_cwd = args[i];
            } else if (std.mem.startsWith(u8, arg, "--cwd=")) {
                project_cwd = arg["--cwd=".len..];
            } else if (std.mem.eql(u8, arg, "--manual")) {
                manual = true;
            } else if (std.mem.eql(u8, arg, "--no-browser")) {
                no_browser = true;
            } else if (std.mem.eql(u8, arg, "--allow-loopback-web-fetch")) {
                allow_loopback = true;
            } else if (std.mem.eql(u8, arg, "--code")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                code_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--code=")) {
                code_override = arg["--code=".len..];
            } else if (std.mem.eql(u8, arg, "--client-id")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                client_id_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--client-id=")) {
                client_id_override = arg["--client-id=".len..];
            } else if (std.mem.eql(u8, arg, "--scope")) {
                i += 1;
                if (i >= args.len) return error.MissingValue;
                scope_override = args[i];
            } else if (std.mem.startsWith(u8, arg, "--scope=")) {
                scope_override = arg["--scope=".len..];
            } else return error.InvalidMcpArguments;
        }
        const entries = try mcp_config.load(a, io, launch_cwd, project_cwd, env, trust_project, false);
        var found: ?mcp_config.Entry = null;
        for (entries) |e| {
            if (mcp_config.sameNamespace(e.name, name)) {
                found = e;
                break;
            }
        }
        const entry = found orelse return error.McpServerNotFound;
        if (entry.transport == .stdio) return error.InvalidMcpArguments;

        const auth_key = try std.fmt.allocPrint(a, "mcp:{s}", .{entry.name});
        const res = try oauth.loginMcpOAuth21(a, io, env, auth_key, entry.url, .{
            .provider = auth_key,
            .manual = manual,
            .no_browser = no_browser,
            .code_override = code_override,
            .client_id_override = client_id_override orelse entry.oauth_client_id,
            .scope_override = scope_override orelse entry.oauth_scope,
            .mcp_url = entry.url,
            .allow_loopback = allow_loopback,
        }, writer);
        try writer.print("Authenticated MCP server '{s}' ({s}, mode 0600) in {s}\n", .{ entry.name, res.kind.label(), res.auth_path });
        return;
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (args.len != 2) return error.InvalidMcpArguments;
        if (args[1].len > 0 and args[1][0] == '-') return error.InvalidMcpArguments;
        const path = try mcp_config.removeServer(a, io, launch_cwd, env, args[1]);
        try writer.print("Removed MCP server '{s}' from {s}\n", .{ args[1], path });
        return;
    }
    return error.InvalidMcpArguments;
}

pub fn runUpdate(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    current_version: []const u8,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    return self_update.run(io, a, launch_cwd, env, current_version, args, writer);
}

pub const ProbeMode = manage_onboarding.ProbeMode;
pub const OnboardingOptions = manage_onboarding.OnboardingOptions;
pub const runInit = manage_onboarding.runInit;
pub const runFirstRunOnboarding = manage_onboarding.runFirstRunOnboarding;
pub const runFirstRunOnboardingWithOptions = manage_onboarding.runFirstRunOnboardingWithOptions;

pub const runPlugin = manage_plugins.runPlugin;
pub const resolveAppPlugin = manage_plugins.resolveAppPlugin;
pub const buildAppPluginArgv = manage_plugins.buildAppPluginArgv;
pub const runAppPlugin = manage_plugins.runAppPlugin;
pub const runWeb = manage_plugins.runWeb;

pub fn sameBaseEndpoint(a: std.mem.Allocator, left: []const u8, right: []const u8) bool {
    const left_n = config.normalizeBaseUrl(a, left) catch return false;
    const right_n = config.normalizeBaseUrl(a, right) catch return false;
    return std.mem.eql(u8, left_n, right_n);
}

fn isDefaultModelsFile(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    path: []const u8,
) bool {
    if (env.get("ZPI_MODELS_FILE")) |override| {
        if (override.len > 0) return false;
    }
    const agent_dir = (mcp_config.resolveAgentDir(a, launch_cwd, env) catch return false) orelse return false;
    const default_path = std.fs.path.join(a, &.{ agent_dir, "models.json" }) catch return false;
    const canonical_a = std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch
        (std.fs.path.resolveAlloc(a, &.{ launch_cwd, path }) catch return false);
    const canonical_b = std.Io.Dir.cwd().realPathFileAlloc(io, default_path, a) catch
        (std.fs.path.resolveAlloc(a, &.{ launch_cwd, default_path }) catch return false);
    if (!std.mem.eql(u8, canonical_a, canonical_b)) return false;

    const auth_path = (oauth.authFilePath(a, env) catch return false) orelse return false;
    const auth_dir = std.fs.path.dirname(auth_path) orelse ".";
    const models_dir = std.fs.path.dirname(canonical_a) orelse ".";
    const canon_auth_dir = std.Io.Dir.cwd().realPathFileAlloc(io, auth_dir, a) catch
        (std.fs.path.resolveAlloc(a, &.{ launch_cwd, auth_dir }) catch return false);
    const canon_models_dir = std.Io.Dir.cwd().realPathFileAlloc(io, models_dir, a) catch
        (std.fs.path.resolveAlloc(a, &.{ launch_cwd, models_dir }) catch return false);
    return std.mem.eql(u8, canon_auth_dir, canon_models_dir);
}

fn normalizeLoginEndpoint(a: std.mem.Allocator, raw: []const u8) anyerror![]const u8 {
    return config.normalizeBaseUrl(a, raw);
}

/// Endpoint a built-in init credential will be bound to. GitHub Copilot's
/// endpoint comes from the token exchange and is checked by the login guard.
pub fn existingProviderEndpoint(entry: *const std.json.ObjectMap, provider: []const u8) ?[]const u8 {
    if (entry.get("baseUrl")) |base| {
        return if (base == .string and base.string.len > 0) base.string else null;
    }
    if (catalog.findProvider(provider)) |bp| return bp.base_url;
    return null;
}

fn modelPinsBaseUrl(model: *const std.json.ObjectMap) bool {
    const base = model.get("baseUrl") orelse return false;
    return base == .string and base.string.len > 0;
}

fn modelEntryPinsBaseUrl(entry: *const std.json.ObjectMap, model_id: []const u8) bool {
    const models_val = entry.get("models") orelse return false;
    if (models_val != .array) return false;
    for (models_val.array.items) |item| {
        if (item != .object) continue;
        const id_val = item.object.get("id") orelse continue;
        if (id_val == .string and std.mem.eql(u8, id_val.string, model_id)) return modelPinsBaseUrl(&item.object);
    }
    return false;
}

/// Provider credentials/headers bind to provider.baseUrl; model and
/// modelOverrides headers bind to that model's effective base URL (its own
/// baseUrl if pinned, else the provider baseUrl).
pub fn clearEndpointBoundFields(entry: *std.json.ObjectMap) void {
    _ = entry.orderedRemove("apiKey");
    _ = entry.orderedRemove("headers");
    if (entry.getPtr("models")) |models_ptr| {
        if (models_ptr.* == .array) {
            for (models_ptr.array.items) |*item| {
                if (item.* != .object) continue;
                if (modelPinsBaseUrl(&item.object)) continue;
                _ = item.object.orderedRemove("headers");
            }
        }
    }
    if (entry.getPtr("modelOverrides")) |overrides_ptr| {
        if (overrides_ptr.* == .object) {
            var it = overrides_ptr.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* != .object) continue;
                if (modelEntryPinsBaseUrl(entry, kv.key_ptr.*)) continue;
                _ = kv.value_ptr.object.orderedRemove("headers");
            }
        }
    }
}

pub fn collectSyncTargets(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    models_file_override: ?[]const u8,
    provider_filter: ?[]const u8,
) ![]catalog.ProviderSyncTarget {
    _ = launch_cwd;
    var targets: std.ArrayList(catalog.ProviderSyncTarget) = .empty;
    const canonical_filter = if (provider_filter) |f| catalog.normalizeProviderAlias(f) else null;
    const providers_obj: ?std.json.ObjectMap = blk: {
        const providers_val = config.loadProviders(a, io, env, models_file_override) catch |err| switch (err) {
            error.InvalidModelsConfig, error.InvalidModelsEnvJson, error.ModelsEnvJsonTooLarge, error.InvalidBaseUrl, error.OutOfMemory, error.Canceled => return err,
            else => break :blk null,
        };
        break :blk if (providers_val) |pv| (if (pv == .object) pv.object else null) else null;
    };

    // Resolve each provider's endpoint and credentials through the same
    // endpoint-bound configuration path used for normal requests, so an
    // endpoint changed by environment or models config can never inherit a
    // credential from another source.
    for (catalog.builtin_providers) |bp| {
        // Skip openai-codex native /models (Codex uses ChatGPT responses backend; enriched via models.dev / builtin).
        if (std.mem.eql(u8, bp.id, "openai-codex")) continue;
        if (canonical_filter) |filter| {
            if (!std.mem.eql(u8, bp.id, filter)) continue;
        }

        const selection = config.load(a, io, env, .{
            .provider = bp.id,
            .models_file = models_file_override,
            .provider_scope = true,
        }) catch |err| switch (err) {
            error.MissingProviderEndpoint,
            error.ProviderNotConfigured,
            error.MissingCredentialEnvironment,
            error.InvalidCredential,
            error.HeadersTooLarge,
            => continue,
            else => return err,
        };

        // OpenRouter's /v1/models is public; other providers require credentials.
        if (selection.api_key.len == 0 and !std.mem.eql(u8, bp.id, "openrouter")) continue;

        const models_url = if (bp.models_url != null and std.mem.eql(u8, selection.base_endpoint, bp.base_url))
            bp.models_url.?
        else blk: {
            const trimmed = std.mem.trimEnd(u8, selection.base_endpoint, "/");
            if (std.mem.endsWith(u8, trimmed, "/models")) break :blk trimmed;
            break :blk try std.fmt.allocPrint(a, "{s}/models", .{trimmed});
        };

        const has_explicit_api = if (providers_obj) |po| blk: {
            const entry = po.get(bp.id) orelse break :blk false;
            break :blk entry == .object and entry.object.get("api") != null;
        } else false;

        try targets.append(a, .{
            .provider = bp.id,
            .api = if (has_explicit_api) selection.api else bp.api,
            .models_url = models_url,
            .credential = selection.api_key,
            .is_oauth_bearer = selection.use_oauth_bearer,
            .extra_headers = selection.headers,
            .subscription = bp.subscription,
            .preserve_builtin_api = !has_explicit_api,
        });
    }

    // Also sync custom providers in models.json that resolve to a base URL and credential.
    if (providers_obj) |po| {
        var it = po.iterator();
        while (it.next()) |kv| {
            const pname = kv.key_ptr.*;
            if (catalog.findProvider(pname) != null) continue;
            if (canonical_filter) |filter| {
                if (!std.mem.eql(u8, pname, filter)) continue;
            }
            if (kv.value_ptr.* != .object) continue;
            const entry = kv.value_ptr.object;
            const bu_val = entry.get("baseUrl") orelse continue;
            if (bu_val != .string or bu_val.string.len == 0) continue;
            const selection = config.load(a, io, env, .{
                .provider = pname,
                .models_file = models_file_override,
                .provider_scope = true,
            }) catch |err| switch (err) {
                error.MissingProviderEndpoint,
                error.ProviderNotConfigured,
                error.MissingCredentialEnvironment,
                error.InvalidCredential,
                error.HeadersTooLarge,
                => continue,
                else => return err,
            };
            const trimmed = std.mem.trimEnd(u8, selection.base_endpoint, "/");
            const models_url = if (std.mem.endsWith(u8, trimmed, "/models"))
                trimmed
            else
                try std.fmt.allocPrint(a, "{s}/models", .{trimmed});
            try targets.append(a, .{
                .provider = pname,
                .api = selection.api,
                .models_url = models_url,
                .credential = selection.api_key,
                .is_oauth_bearer = selection.use_oauth_bearer,
                .extra_headers = selection.headers,
            });
        }
    }

    return targets.toOwnedSlice(a);
}

fn authStatus(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    models_file_override: ?[]const u8,
    writer: *std.Io.Writer,
) !void {
    const path = resolveModelsFilePath(a, launch_cwd, env, models_file_override) catch null;
    const auth_path = oauth.authFilePath(a, env) catch null;
    const providers_obj: ?std.json.ObjectMap = blk: {
        const providers_val = config.loadProviders(a, io, env, models_file_override) catch |err| switch (err) {
            error.InvalidModelsConfig, error.InvalidModelsEnvJson, error.ModelsEnvJsonTooLarge, error.InvalidBaseUrl, error.OutOfMemory, error.Canceled => return err,
            else => break :blk null,
        };
        break :blk if (providers_val) |pv| (if (pv == .object) pv.object else null) else null;
    };
    const stored_auth = oauth.loadAll(a, io, env) catch &[_]oauth.NamedCredential{};
    const now = oauth.nowEpochSeconds(io);

    const user_settings = settings_mod.load(a, io, launch_cwd, env) catch settings_mod.Settings{};
    const def_prov = user_settings.default_provider orelse "openai";
    if (!config.isSafeIdentifier(def_prov)) return error.InvalidSettings;
    try writer.print("Default provider: {s}\n", .{def_prov});
    if (path) |p| try writer.print("Models file:      {s}\n", .{p});
    if (auth_path) |ap| try writer.print("Auth file:        {s}\n", .{ap});
    try writer.writeAll("\nProviders (presence only; secrets are never shown):\n");

    for (catalog.builtin_providers) |bp| {
        const cfg_entry = if (providers_obj) |po| po.get(bp.id) else null;
        const oauth_entry = findNamedCred(stored_auth, bp.id);
        try writer.print("  {s:<16} ", .{bp.id});
        try writeProviderCredStatus(writer, env, cfg_entry, bp.env_keys, oauth_entry, now);
        try writer.writeByte('\n');
    }
    if (providers_obj) |po| {
        var it = po.iterator();
        while (it.next()) |kv| {
            const pname = kv.key_ptr.*;
            if (catalog.findProvider(pname) != null) continue;
            const oauth_entry = findNamedCred(stored_auth, pname);
            try writer.print("  {s:<16} ", .{pname});
            try writeProviderCredStatus(writer, env, kv.value_ptr.*, &.{}, oauth_entry, now);
            try writer.writeByte('\n');
        }
    }

    var has_mcp_auth = false;
    for (stored_auth) |sc| {
        if (!std.mem.startsWith(u8, sc.provider, "mcp:")) continue;
        if (!config.isSafeIdentifier(sc.provider)) continue;
        if (!has_mcp_auth) {
            try writer.writeAll("\nMCP OAuth tokens (redacted):\n");
            has_mcp_auth = true;
        }
        try writer.print("  {s:<16} ", .{sc.provider});
        try writeOAuthEntryStatus(writer, sc.cred, now);
        try writer.writeByte('\n');
    }
}

fn findNamedCred(list: []const oauth.NamedCredential, provider: []const u8) ?oauth.StoredCredential {
    for (list) |item| {
        if (std.mem.eql(u8, item.provider, provider)) return item.cred;
    }
    return null;
}

fn writeProviderCredStatus(
    writer: *std.Io.Writer,
    env: *const std.process.Environ.Map,
    cfg_entry: ?std.json.Value,
    env_keys: []const []const u8,
    oauth_entry: ?oauth.StoredCredential,
    now: i64,
) !void {
    if (cfg_entry) |entry| {
        if (entry == .object) {
            if (entry.object.get("apiKey")) |kval| {
                if (kval == .string and kval.string.len > 0) {
                    const raw = kval.string;
                    if (std.mem.startsWith(u8, raw, "$") and validEnvName(raw[1..])) {
                        const var_name = raw[1..];
                        const present = if (env.get(var_name)) |v| v.len > 0 else false;
                        try writer.print("configured via models.json (${s}: {s})", .{ var_name, if (present) "set" else "unset" });
                        return;
                    }
                    try writer.writeAll("configured via models.json (stored credential, redacted)");
                    return;
                }
            }
        }
    }
    for (env_keys) |env_name| {
        if (env.get(env_name)) |v| {
            if (v.len > 0) {
                try writer.print("set via env {s}", .{env_name});
                return;
            }
        }
    }
    if (oauth_entry) |cred| {
        try writeOAuthEntryStatus(writer, cred, now);
        return;
    }
    try writer.writeAll("not set");
}

fn writeOAuthEntryStatus(writer: *std.Io.Writer, cred: oauth.StoredCredential, now: i64) !void {
    if (cred.kind == .api_key) {
        try writer.writeAll("logged in via auth.json (api_key, redacted)");
        return;
    }
    if (cred.expires > 0 and now >= cred.expires) {
        if (cred.refresh != null) {
            try writer.writeAll("logged in via auth.json (oauth, expired; auto-refreshable)");
        } else {
            try writer.writeAll("logged in via auth.json (oauth, expired; re-login needed)");
        }
    } else if (cred.expires > 0) {
        const rem_mins = @divTrunc(cred.expires - now, 60);
        try writer.print("logged in via auth.json (oauth, active, ~{d}m remaining{s})", .{
            rem_mins,
            if (cred.refresh != null) ", refreshable" else "",
        });
    } else {
        try writer.writeAll("logged in via auth.json (oauth, active)");
    }
}

fn formatContextLabel(a: std.mem.Allocator, ctx: u32) ![]const u8 {
    if (ctx == 0) return "unknown";
    if (ctx >= 1_000_000) return try std.fmt.allocPrint(a, "{d}M", .{ctx / 1_000_000});
    if (ctx >= 1_000) return try std.fmt.allocPrint(a, "{d}k", .{ctx / 1_000});
    return try std.fmt.allocPrint(a, "{d}", .{ctx});
}

fn formatCostLabel(a: std.mem.Allocator, provider: []const u8, maybe_cost: ?config.ModelCost) ![]const u8 {
    if (catalog.findProvider(provider)) |bp| {
        if (bp.subscription) return "subscription";
    }
    const c = maybe_cost orelse return "cost=n/a";
    if (c.isZero()) return "free/sub";
    return try std.fmt.allocPrint(a, "${d:.2}/${d:.2}", .{ c.input, c.output });
}

fn parseRemoteTransport(raw: []const u8) ?mcp_config.Transport {
    if (std.mem.eql(u8, raw, "http") or std.mem.eql(u8, raw, "streamable-http")) return .http;
    if (std.mem.eql(u8, raw, "sse")) return .sse;
    return null;
}

fn parseHeaderPair(raw: []const u8) !mcp_config.Header {
    const sep = std.mem.indexOfScalar(u8, raw, '=') orelse std.mem.indexOfScalar(u8, raw, ':') orelse return error.InvalidMcpArguments;
    const name = std.mem.trim(u8, raw[0..sep], " \t");
    const value = std.mem.trim(u8, raw[sep + 1 ..], " \t");
    if (name.len == 0) return error.InvalidMcpArguments;
    return .{ .name = name, .value = value };
}

pub fn resolveModelsFilePath(
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    override_path: ?[]const u8,
) ![]const u8 {
    if (override_path) |p| return p;
    if (env.get("ZPI_MODELS_FILE")) |p| {
        if (p.len > 0) return p;
    }
    const dir = (try mcp_config.resolveAgentDir(a, launch_cwd, env)) orelse return error.MissingHome;
    return try std.fs.path.join(a, &.{ dir, "models.json" });
}

pub fn readJsonObjectOrEmpty(a: std.mem.Allocator, io: std.Io, path: []const u8) !std.json.ObjectMap {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_file_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .empty,
        error.StreamTooLong => return error.InvalidModelsConfig,
        else => return err,
    };
    if (text.len > max_file_bytes) return error.InvalidModelsConfig;
    const normalized = try models_json.normalize(a, text);
    const parsed = std.json.parseFromSlice(std.json.Value, a, normalized, .{ .parse_numbers = false }) catch return error.InvalidModelsConfig;
    if (parsed.value != .object) return error.InvalidModelsConfig;
    return parsed.value.object;
}

pub fn validProviderName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.')) return false;
    }
    return true;
}

fn validAuthProviderName(name: []const u8) bool {
    if (std.mem.startsWith(u8, name, "mcp:")) {
        return mcp_config.validateServerName(name[4..]);
    }
    return validProviderName(name);
}

fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

fn validApiString(name: []const u8) bool {
    return std.mem.eql(u8, name, "openai-completions") or
        std.mem.eql(u8, name, "openai-responses") or
        std.mem.eql(u8, name, "anthropic-messages") or
        std.mem.eql(u8, name, "gemini-generate-content") or
        std.mem.eql(u8, name, "google-generative-ai") or
        std.mem.eql(u8, name, "gemini");
}

fn apiLabel(api: config.Api) []const u8 {
    return api.label();
}

const auth_help = formatHelp(
    \\Usage:
    \\  {[cmd]s} auth status [--models-file PATH]
    \\  {[cmd]s} auth login <provider> [--manual] [--no-browser] [--stdin] [--code CODE] [--client-id ID] [--scope SCOPE] [--allow-loopback-web-fetch]
    \\  {[cmd]s} auth logout <provider>
    \\  {[cmd]s} auth set <provider> [--api-key-env ENV | --stdin] [--base-url URL] [--api API] [--models-file PATH]
    \\  {[cmd]s} auth remove <provider> [--models-file PATH]
    \\
    \\Supported login providers:
    \\  openai-codex (codex), github-copilot (copilot), anthropic (claude),
    \\  gemini (google-gemini-cli), openrouter, opencode-go (opencode), mcp:<name>
    \\
    \\Credentials are stored with 0600 permissions and never printed to stdout/stderr.
    \\
);

const models_help = formatHelp(
    \\Usage:
    \\  {[cmd]s} models list [--provider NAME] [--models-file PATH] [--all]
    \\  {[cmd]s} models sync [--provider NAME] [--no-models-dev] [--models-dev-url URL] [--models-file PATH] [--no-proxy]
    \\  {[cmd]s} models set-default <provider>/<model>
    \\
);

const mcp_help = formatHelp(
    \\Usage:
    \\  {[cmd]s} mcp list [--cwd PATH] [--trust-project-mcp] [--no-mcp-config]
    \\  {[cmd]s} mcp add <name> -- <command> [args...]
    \\  {[cmd]s} mcp add <name> --url <url> [--transport http|sse] [--header K=V]... [--oauth] [--oauth-client-id ID] [--oauth-scope SCOPE]
    \\  {[cmd]s} mcp login <name> [--manual] [--no-browser] [--code CODE] [--client-id ID] [--scope SCOPE] [--allow-loopback-web-fetch]
    \\  {[cmd]s} mcp remove <name>
    \\  {[cmd]s} mcp serve [--http] [--port PORT] [--workspace DIR] [--read-only] [--allow-playground] [--cors-origin ORIGIN]
    \\
);

test {
    _ = @import("plugin_install.zig");
    _ = self_update;
    _ = manage_onboarding;
    _ = manage_plugins;
    _ = @import("manage/tests.zig");
}
