//! First-run onboarding and `zpi init` setup wizard.
const std = @import("std");
const terminal = @import("platform").terminal;
const sandbox = @import("sandbox");
const config = @import("config");
const catalog = @import("catalog");
const oauth = @import("oauth");
const mcp_config = @import("mcp_config");
const build_options = @import("build_options");
const manage = @import("../manage.zig");
const formatHelp = manage.formatHelp;

pub const ProbeMode = enum { auto, force, disabled };

pub const OnboardingOptions = struct {
    explicit_init: bool = false,
    probe_mode: ProbeMode = .auto,
    no_proxy: bool = false,
};

fn probeDisabledByEnv(env: *const std.process.Environ.Map) bool {
    const val = env.get("ZPI_NO_MODEL_PROBE") orelse return false;
    return val.len > 0 and !std.mem.eql(u8, val, "0");
}

fn shouldProbeModels(opts: OnboardingOptions, is_tty: bool, env: *const std.process.Environ.Map) bool {
    return switch (opts.probe_mode) {
        .force => true,
        .disabled => false,
        .auto => is_tty and !probeDisabledByEnv(env),
    };
}

/// Explicit `zpi init` interactive setup wizard (can be re-run anytime).
pub fn runInit(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    input_file: std.Io.File,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
) !void {
    return runInitWithOptions(io, a, launch_cwd, env, input_file, args, writer, .{
        .explicit_init = true,
        .probe_mode = .auto,
        .no_proxy = false,
    });
}

fn runInitWithOptions(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    input_file: std.Io.File,
    args: []const [:0]const u8,
    writer: *std.Io.Writer,
    opts: OnboardingOptions,
) !void {
    var effective = opts;
    var saw_probe = false;
    var saw_no_probe = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try writer.writeAll(comptime formatHelp(
                \\Usage: {[cmd]s} init [--probe-models | --no-probe] [--no-proxy]
                \\
                \\Interactive setup wizard to configure a provider credential (API key or OAuth),
                \\auto-discover models via /models (in interactive TTYs, or with --probe-models),
                \\choose a default model, and check OS sandbox availability.
                \\
                \\Options:
                \\  --probe-models  Probe <base_url>/models even on non-TTY stdin (API key before model)
                \\  --no-probe      Skip automatic /models probing (also ZPI_NO_MODEL_PROBE=1)
                \\  --no-proxy      Bypass HTTP(S)_PROXY during /models discovery
                \\
                \\Credentials are stored in ~/.zpi/{[profile]s}/auth.json (mode 0600) and defaults in
                \\~/.zpi/{[profile]s}/settings.json.
                \\
            ));
            return;
        } else if (std.mem.eql(u8, arg, "--probe-models")) {
            saw_probe = true;
            effective.probe_mode = .force;
        } else if (std.mem.eql(u8, arg, "--no-probe")) {
            saw_no_probe = true;
            effective.probe_mode = .disabled;
        } else if (std.mem.eql(u8, arg, "--no-proxy")) {
            effective.no_proxy = true;
        } else {
            return error.InvalidManageArguments;
        }
    }
    if (saw_probe and saw_no_probe) return error.InvalidManageArguments;
    const ok = try runFirstRunOnboardingImpl(io, a, launch_cwd, env, input_file, writer, effective);
    if (!ok) {
        try writer.writeAll("Setup canceled.\n");
    }
}

/// Interactive first-run onboarding when launched in a TTY with no configured
/// provider credentials. Saves credentials (mode 0600) and defaultProvider/Model.
/// Returns true if setup completed, false if the user chose to cancel.
pub fn runFirstRunOnboarding(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    input_file: std.Io.File,
    writer: *std.Io.Writer,
) !bool {
    return runFirstRunOnboardingWithOptions(io, a, launch_cwd, env, input_file, writer, .{});
}

pub fn runFirstRunOnboardingWithOptions(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    input_file: std.Io.File,
    writer: *std.Io.Writer,
    opts: OnboardingOptions,
) !bool {
    var effective = opts;
    effective.explicit_init = false;
    return runFirstRunOnboardingImpl(io, a, launch_cwd, env, input_file, writer, effective);
}

fn runFirstRunOnboardingImpl(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    input_file: std.Io.File,
    writer: *std.Io.Writer,
    opts: OnboardingOptions,
) !bool {
    const explicit_init = opts.explicit_init;
    const is_tty = try input_file.isTty(io);
    const Choice = struct {
        key: []const u8,
        provider: [:0]const u8,
        default_model: []const u8,
        label: []const u8,
        oauth_only: bool = false,
        supports_oauth: bool = false,
    };
    const choices = [_]Choice{
        .{ .key = "1", .provider = "openai", .default_model = "gpt-5", .label = "OpenAI (API key)" },
        .{ .key = "2", .provider = "anthropic", .default_model = "claude-sonnet-4-6", .label = "Anthropic (API key or OAuth)", .supports_oauth = true },
        .{ .key = "3", .provider = "gemini", .default_model = "gemini-2.5-pro", .label = "Google Gemini (API key or OAuth)", .supports_oauth = true },
        .{ .key = "4", .provider = "openai-codex", .default_model = "gpt-5.3-codex", .label = "OpenAI Codex / ChatGPT Plus (OAuth)", .oauth_only = true, .supports_oauth = true },
        .{ .key = "5", .provider = "github-copilot", .default_model = "gpt-4.1", .label = "GitHub Copilot (OAuth)", .oauth_only = true, .supports_oauth = true },
        .{ .key = "6", .provider = "openrouter", .default_model = "anthropic/claude-sonnet-4.5", .label = "OpenRouter (API key)" },
    };

    if (explicit_init) {
        try writer.writeAll("\nWelcome to Zpi setup.\n\nChoose a provider to configure:\n");
    } else {
        try writer.writeAll("\nWelcome to Zpi — no provider credentials are configured yet.\n\nChoose a provider to set up:\n");
    }
    for (choices) |c| {
        try writer.print("  {s}) {s}\n", .{ c.key, c.label });
    }
    try writer.writeAll("  7) Custom provider (OpenAI / Anthropic / Gemini compatible relay)\n");
    try writer.writeAll("  q) Cancel\n\nSelection [1-7/q]: ");
    try writer.flush();

    const sel_raw = (try readOnboardingLine(a, io, input_file)) orelse return false;
    const sel = std.mem.trim(u8, sel_raw, " \t\r\n");
    if (sel.len == 0 or std.ascii.eqlIgnoreCase(sel, "q") or std.ascii.eqlIgnoreCase(sel, "quit")) return false;

    if (std.mem.eql(u8, sel, "7") or std.ascii.eqlIgnoreCase(sel, "custom")) {
        return runCustomProviderOnboarding(io, a, launch_cwd, env, input_file, writer, opts);
    }

    const chosen: Choice = for (choices) |c| {
        if (std.mem.eql(u8, sel, c.key) or std.ascii.eqlIgnoreCase(sel, c.provider)) break c;
    } else {
        try writer.writeAll("Invalid selection. Run `" ++ build_options.command ++ " auth login <provider>` or `" ++ build_options.command ++ " auth set <provider> --stdin` anytime.\n");
        try writer.flush();
        return false;
    };

    var use_oauth = chosen.oauth_only;
    if (chosen.supports_oauth and !chosen.oauth_only) {
        try writer.print("Use [1] API key or [2] OAuth login for {s}? [1]: ", .{chosen.provider});
        try writer.flush();
        const mode_raw = (try readOnboardingLine(a, io, input_file)) orelse return false;
        const mode = std.mem.trim(u8, mode_raw, " \t\r\n");
        if (std.mem.eql(u8, mode, "2") or std.ascii.eqlIgnoreCase(mode, "oauth")) use_oauth = true;
    }

    if (try setupCredentialEndpointConflict(a, io, env, chosen.provider, use_oauth)) |conflict| {
        try writer.print(
            "Kept existing auth.json credential for '{s}': it is bound to {s}, while this setup targets {s}. Run `zpi auth logout {s}` and remove any conflicting models.json baseUrl before configuring a different endpoint.\n",
            .{ chosen.provider, conflict.existing, conflict.target, chosen.provider },
        );
        try writer.flush();
        return false;
    }

    var saved_secret: []const u8 = "";
    var pre_probed_models: []catalog.ModelEntry = &.{};
    var pre_selected_model: ?[]const u8 = null;
    const strict_scripted_probe = !is_tty and opts.probe_mode == .force and !use_oauth and !std.mem.eql(u8, chosen.provider, "openai-codex");
    if (use_oauth) {
        const login_args = [_][:0]const u8{ "login", chosen.provider };
        manage.runAuth(io, a, launch_cwd, env, &login_args, null, writer) catch |err| switch (err) {
            error.CredentialEndpointConflict => return false,
            else => return err,
        };
    } else {
        // Disable terminal echo BEFORE printing the prompt so fast paste /
        // automated PTY input cannot echo the secret before tcsetattr runs.
        const saved = if (is_tty) try terminal.hideEcho(input_file.handle) else null;
        defer if (saved) |mode| terminal.restore(input_file.handle, mode) catch {};

        try writer.print("Paste {s} API key (input hidden): ", .{chosen.provider});
        try writer.flush();
        const secret_raw = (try readOnboardingLine(a, io, input_file)) orelse return false;
        try writer.writeByte('\n');
        const secret = std.mem.trim(u8, secret_raw, " \t\r\n");
        if (secret.len == 0) return false;
        saved_secret = secret;
        const builtin = catalog.findProvider(chosen.provider) orelse return error.ProviderNotConfigured;

        // For non-TTY `--probe-models`, complete discovery and picker selection
        // BEFORE committing auth.json / models.json so failed discovery never
        // writes partial configuration or misinterprets scripted picker input.
        if (strict_scripted_probe) {
            const probe_headers = oauth.providerRuntimeHeaders(a, chosen.provider, .{ .access = secret }) catch &.{};
            const probe_url = builtin.models_url orelse try buildModelsProbeUrl(a, builtin.base_url);
            const redacted_probe = config.redactEndpoint(a, probe_url) catch probe_url;
            try writer.print("Probing {s}...\n", .{redacted_probe});
            try writer.flush();
            const discovered = catalog.probeNativeModels(a, io, env, .{
                .provider = chosen.provider,
                .api = builtin.api,
                .models_url = probe_url,
                .credential = secret,
                .extra_headers = probe_headers,
                .subscription = builtin.subscription,
                .preserve_builtin_api = true,
                .proxy_policy = if (opts.no_proxy) .none else .system,
            }, 5_000) catch |err| {
                try writer.print("Could not fetch /models ({s}); aborting non-interactive --probe-models setup without saving configuration.\n", .{@errorName(err)});
                try writer.flush();
                return error.ModelDiscoveryFailed;
            };
            if (!hasSelectableOnboardingModel(discovered)) {
                try writer.writeAll("Could not fetch /models (empty or invalid model list); aborting non-interactive --probe-models setup without saving configuration.\n");
                try writer.flush();
                return error.ModelDiscoveryFailed;
            }
            pre_selected_model = (try selectOnboardingModel(io, a, input_file, writer, discovered, chosen.default_model)) orelse return false;
            pre_probed_models = discovered;
        }

        const saved_path = try oauth.save(a, io, env, chosen.provider, .{
            .kind = .api_key,
            .access = secret,
            .endpoint = builtin.base_url,
        });
        defer a.free(saved_path);
        try writer.print("Saved {s} API key to {s} (mode 0600).\n", .{ chosen.provider, saved_path });
    }
    // A models.json apiKey would shadow the credential just saved to auth.json,
    // but only drop it when it targets the same endpoint as the new credential.
    switch (try removeProviderModelApiKey(a, io, launch_cwd, env, chosen.provider)) {
        .removed, .unchanged => {},
        .kept_endpoint_conflict => try writer.print(
            "Kept existing models.json apiKey for '{s}': it is bound to a different endpoint than the new credential. Remove the conflicting baseUrl or set apiKey explicitly in models.json to use the new credential.\n",
            .{chosen.provider},
        ),
        .skipped_invalid_models => try writer.print(
            "Warning: models.json could not be read or is invalid; left it unchanged. The {s} credential was saved to auth.json.\n",
            .{chosen.provider},
        ),
    }

    var selected_model: []const u8 = pre_selected_model orelse chosen.default_model;
    if (pre_probed_models.len > 0) {
        if (catalog.mergeIntoCache(a, io, env, pre_probed_models)) |_| {
            try writer.print("Cached {d} discovered model(s) for /model.\n", .{pre_probed_models.len});
        } else |_| {}
    } else if (shouldProbeModels(opts, is_tty, env) and !std.mem.eql(u8, chosen.provider, "openai-codex")) {
        if (catalog.findProvider(chosen.provider)) |builtin| {
            var probe_cred: []const u8 = saved_secret;
            var probe_oauth_bearer = false;
            var probe_headers: []const std.http.Header = &.{};
            var probe_url_opt: ?[]const u8 = null;

            if (use_oauth) {
                if (oauth.load(a, io, env, chosen.provider) catch null) |cred| {
                    probe_cred = cred.access;
                    probe_oauth_bearer = cred.kind == .oauth;
                    probe_headers = oauth.providerRuntimeHeaders(a, chosen.provider, cred) catch &.{};
                    if (cred.endpoint) |ep| {
                        const norm = config.normalizeBaseUrl(a, ep) catch null;
                        if (norm) |n| {
                            if (manage.sameBaseEndpoint(a, n, builtin.base_url)) {
                                probe_url_opt = builtin.models_url orelse try buildModelsProbeUrl(a, n);
                            } else {
                                probe_url_opt = try buildModelsProbeUrl(a, n);
                            }
                        }
                    } else {
                        probe_url_opt = builtin.models_url orelse try buildModelsProbeUrl(a, builtin.base_url);
                    }
                }
            } else if (probe_cred.len > 0) {
                probe_headers = oauth.providerRuntimeHeaders(a, chosen.provider, .{ .access = probe_cred }) catch &.{};
                probe_url_opt = builtin.models_url orelse try buildModelsProbeUrl(a, builtin.base_url);
            }

            if (probe_url_opt) |probe_url| {
                const redacted_probe = config.redactEndpoint(a, probe_url) catch probe_url;
                try writer.print("Probing {s}...\n", .{redacted_probe});
                try writer.flush();
                if (catalog.probeNativeModels(a, io, env, .{
                    .provider = chosen.provider,
                    .api = builtin.api,
                    .models_url = probe_url,
                    .credential = probe_cred,
                    .is_oauth_bearer = probe_oauth_bearer,
                    .extra_headers = probe_headers,
                    .subscription = builtin.subscription,
                    .preserve_builtin_api = true,
                    .proxy_policy = if (opts.no_proxy) .none else .system,
                }, 5_000)) |discovered| {
                    if (hasSelectableOnboardingModel(discovered)) {
                        if (try selectOnboardingModel(io, a, input_file, writer, discovered, chosen.default_model)) |picked| {
                            selected_model = picked;
                        } else {
                            return false;
                        }
                        if (catalog.mergeIntoCache(a, io, env, discovered)) |_| {
                            try writer.print("Cached {d} discovered model(s) for /model.\n", .{discovered.len});
                        } else |_| {}
                    }
                } else |err| {
                    try writer.print("Could not fetch /models ({s}); using default model {s}.\n", .{ @errorName(err), chosen.default_model });
                }
            }
        }
    }

    const default_spec = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ chosen.provider, selected_model }, 0);
    defer a.free(default_spec);
    const set_default_args = [_][:0]const u8{ "set-default", default_spec };
    try manage.runModels(io, a, launch_cwd, env, &set_default_args, writer);
    if (sandbox.detectBackend(io, .auto)) |backend| {
        try writer.print("OS sandbox: {s} (default: workspace-write + /tmp).\n", .{@tagName(backend)});
    } else |_| {
        try writer.writeAll("Warning: OS sandbox unavailable on this host (install bwrap on Linux or pass --require-sandbox to fail closed).\n");
    }
    if (explicit_init) {
        try writer.writeAll("Setup complete — run `" ++ build_options.command ++ "` to start or `" ++ build_options.command ++ " doctor` to verify.\n");
    } else {
        try writer.writeAll("Setup complete — starting Zpi...\n\n");
    }
    try writer.flush();
    return true;
}

fn buildModelsProbeUrl(a: std.mem.Allocator, normalized_base_url: []const u8) ![]const u8 {
    const trimmed = std.mem.trimEnd(u8, normalized_base_url, "/");
    if (std.mem.endsWith(u8, trimmed, "/models")) return try a.dupe(u8, trimmed);
    return try std.fmt.allocPrint(a, "{s}/models", .{trimmed});
}

fn formatCompactUsd(buf: []u8, value: f64) []const u8 {
    const raw = std.fmt.bufPrint(buf, "{d:.2}", .{value}) catch return "?";
    var end = raw.len;
    if (std.mem.indexOfScalar(u8, raw, '.') != null) {
        while (end > 0 and raw[end - 1] == '0') end -= 1;
        if (end > 0 and raw[end - 1] == '.') end -= 1;
    }
    return raw[0..end];
}

fn formatCompactCtx(buf: []u8, ctx: u32) []const u8 {
    if (ctx == 0) return "";
    if (ctx >= 1_000_000) {
        const rem = ctx % 1_000_000;
        if (rem < 100_000) {
            return std.fmt.bufPrint(buf, "{d}M", .{ctx / 1_000_000}) catch "";
        }
        const tenths = (rem + 50_000) / 100_000;
        if (tenths >= 10) {
            return std.fmt.bufPrint(buf, "{d}M", .{(ctx / 1_000_000) + 1}) catch "";
        }
        return std.fmt.bufPrint(buf, "{d}.{d}M", .{ ctx / 1_000_000, tenths }) catch "";
    }
    if (ctx >= 1_000) {
        return std.fmt.bufPrint(buf, "{d}k", .{(ctx + 500) / 1_000}) catch "";
    }
    return std.fmt.bufPrint(buf, "{d}", .{ctx}) catch "";
}

fn formatOnboardingModelMeta(a: std.mem.Allocator, entry: catalog.ModelEntry, recommended: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var ctx_buf: [24]u8 = undefined;
    const ctx_str = formatCompactCtx(&ctx_buf, entry.context_window);
    if (ctx_str.len > 0) {
        try out.appendSlice(a, ctx_str);
    }
    if (entry.cost) |cost| {
        if (out.items.len > 0) try out.appendSlice(a, " · ");
        if (cost.isZero()) {
            try out.appendSlice(a, "sub");
        } else {
            var in_buf: [24]u8 = undefined;
            var out_buf: [24]u8 = undefined;
            try out.appendSlice(a, "$");
            try out.appendSlice(a, formatCompactUsd(&in_buf, cost.input));
            try out.appendSlice(a, "/$");
            try out.appendSlice(a, formatCompactUsd(&out_buf, cost.output));
        }
    }
    if (entry.reasoning or entry.vision) {
        if (out.items.len > 0) try out.appendSlice(a, " · ");
        if (entry.reasoning) try out.append(a, 'R');
        if (entry.reasoning and entry.vision) try out.append(a, ' ');
        if (entry.vision) try out.append(a, 'V');
    }
    if (recommended) {
        if (out.items.len > 0) try out.appendSlice(a, " ");
        try out.appendSlice(a, "(recommended)");
    }
    return try out.toOwnedSlice(a);
}

fn isValidOnboardingModelId(id: []const u8) bool {
    if (!config.isSafeIdentifier(id)) return false;
    config.validateModelId(id) catch return false;
    return true;
}

fn hasSelectableOnboardingModel(entries: []const catalog.ModelEntry) bool {
    for (entries) |entry| {
        if (isValidOnboardingModelId(entry.id)) return true;
    }
    return false;
}

fn providerEndpointWillChange(
    a: std.mem.Allocator,
    io: std.Io,
    models_path: []const u8,
    provider_id: []const u8,
    normalized_base_url: []const u8,
) bool {
    const existing_root = manage.readJsonObjectOrEmpty(a, io, models_path) catch return false;
    const provs = existing_root.get("providers") orelse return false;
    if (provs != .object) return false;
    const entry = provs.object.get(provider_id) orelse return false;
    if (entry != .object) return false;
    if (manage.existingProviderEndpoint(&entry.object, provider_id)) |old_endpoint| {
        return !manage.sameBaseEndpoint(a, old_endpoint, normalized_base_url);
    }
    return true;
}

fn onboardingMatchesFilter(id: []const u8, filter_query: []const u8) bool {
    if (filter_query.len == 0) return true;
    var it = std.mem.tokenizeAny(u8, filter_query, " \t");
    while (it.next()) |token| {
        if (std.ascii.findIgnoreCase(id, token) == null) return false;
    }
    return true;
}

pub fn selectOnboardingModel(
    io: std.Io,
    a: std.mem.Allocator,
    input_file: std.Io.File,
    writer: *std.Io.Writer,
    entries: []const catalog.ModelEntry,
    preferred_default: ?[]const u8,
) !?[]const u8 {
    if (entries.len == 0) return null;

    var ordered_list: std.ArrayList(usize) = .empty;
    defer ordered_list.deinit(a);
    for (entries, 0..) |entry, i| {
        if (!isValidOnboardingModelId(entry.id)) continue;
        try ordered_list.append(a, i);
    }
    if (ordered_list.items.len == 0) return null;
    const ordered = ordered_list.items;
    if (preferred_default) |pref| {
        for (ordered, 0..) |idx, pos| {
            if (std.ascii.eqlIgnoreCase(entries[idx].id, pref)) {
                if (pos > 0) {
                    var j = pos;
                    while (j > 0) : (j -= 1) ordered[j] = ordered[j - 1];
                    ordered[0] = idx;
                }
                break;
            }
        }
    }

    var filter_query: []const u8 = "";
    var page_limit: usize = 15;
    var visible: std.ArrayList(usize) = .empty;
    defer visible.deinit(a);

    while (true) {
        visible.clearRetainingCapacity();
        for (ordered) |idx| {
            if (onboardingMatchesFilter(entries[idx].id, filter_query)) {
                try visible.append(a, idx);
            }
        }

        if (filter_query.len == 0) {
            try writer.print("\nDiscovered {d} model(s):\n", .{ordered.len});
        } else {
            try writer.print("\nFiltered models ({d}/{d}) matching \"{s}\":\n", .{ visible.items.len, ordered.len, filter_query });
        }

        const show_count = @min(visible.items.len, page_limit);
        var pad_width: usize = 12;
        for (visible.items[0..show_count]) |idx| {
            pad_width = @max(pad_width, @min(entries[idx].id.len, 44));
        }

        for (visible.items[0..show_count], 0..) |idx, row_i| {
            const entry = entries[idx];
            const is_rec = row_i == 0 and filter_query.len == 0 and preferred_default != null and std.ascii.eqlIgnoreCase(entry.id, preferred_default.?);
            const meta = try formatOnboardingModelMeta(a, entry, is_rec);
            try writer.print("  {d:>2}) {s}", .{ row_i + 1, entry.id });
            if (meta.len > 0) {
                const spaces = if (entry.id.len < pad_width) (pad_width - entry.id.len) + 2 else 2;
                var s: usize = 0;
                while (s < spaces) : (s += 1) try writer.writeByte(' ');
                try writer.writeAll(meta);
            }
            try writer.writeByte('\n');
        }
        if (visible.items.len > show_count) {
            try writer.print("  ... and {d} more (type '/keyword' to filter, 'all' to show all {d}, or a model ID)\n", .{ visible.items.len - show_count, visible.items.len });
        }
        if (visible.items.len == 0) {
            try writer.writeAll("  (no matches — type '/' to clear filter, or enter a literal model ID)\n");
            try writer.writeAll("Enter /filter, '/' to reset, or model ID: ");
        } else {
            try writer.print("Select model [1-{d}, /filter, or model ID] [1]: ", .{show_count});
        }
        try writer.flush();

        const raw = (try readOnboardingLine(a, io, input_file)) orelse return null;
        const trimmed = std.mem.trim(u8, raw, " \t\r\n");
        if (trimmed.len == 0) {
            if (visible.items.len > 0) return entries[visible.items[0]].id;
            continue;
        }
        if (trimmed[0] == '/') {
            filter_query = try a.dupe(u8, std.mem.trim(u8, trimmed[1..], " \t"));
            page_limit = 15;
            continue;
        }
        if (std.ascii.eqlIgnoreCase(trimmed, "all")) {
            page_limit = @max(visible.items.len, page_limit);
            continue;
        }
        if (std.fmt.parseInt(usize, trimmed, 10)) |num| {
            if (num >= 1 and num <= show_count) {
                return entries[visible.items[num - 1]].id;
            }
            try writer.print("Selection out of range (1-{d}). Type 'all' to show more, '/filter', or a model ID.\n", .{show_count});
            continue;
        } else |_| {}
        if (isValidOnboardingModelId(trimmed)) {
            return try a.dupe(u8, trimmed);
        }
        try writer.writeAll("Invalid selection or model ID. Try again.\n");
    }
}

fn runCustomProviderOnboarding(
    io: std.Io,
    a: std.mem.Allocator,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    input_file: std.Io.File,
    writer: *std.Io.Writer,
    opts: OnboardingOptions,
) !bool {
    const explicit_init = opts.explicit_init;
    try writer.writeAll("\nConfigure Custom Provider:\n");
    try writer.writeAll("Provider ID (e.g. my-relay) [custom]: ");
    try writer.flush();
    const raw_pid = (try readOnboardingLine(a, io, input_file)) orelse return false;
    const trimmed_pid = std.mem.trim(u8, raw_pid, " \t\r\n");
    const provider_id = if (trimmed_pid.len > 0) trimmed_pid else "custom";
    if (!manage.validProviderName(provider_id)) {
        try writer.writeAll("Invalid provider ID (use letters, digits, '_', '-', '.').\n");
        try writer.flush();
        return false;
    }

    try writer.writeAll("Base URL (e.g. http://127.0.0.1:3425/v1): ");
    try writer.flush();
    const raw_url = (try readOnboardingLine(a, io, input_file)) orelse return false;
    const base_url = std.mem.trim(u8, raw_url, " \t\r\n");
    if (base_url.len == 0) {
        try writer.writeAll("Invalid Base URL (must start with http:// or https://).\n");
        try writer.flush();
        return false;
    }
    const normalized_base_url = config.normalizeBaseUrl(a, base_url) catch {
        try writer.writeAll("Invalid Base URL (must be an http:// or https:// URL without query or fragment).\n");
        try writer.flush();
        return false;
    };

    try writer.writeAll("API protocol:\n  1) openai-completions (default)\n  2) openai-responses\n  3) anthropic-messages\n  4) google-generative-ai\nSelection [1]: ");
    try writer.flush();
    const raw_api = (try readOnboardingLine(a, io, input_file)) orelse return false;
    const trimmed_api = std.mem.trim(u8, raw_api, " \t\r\n");
    const api_name: []const u8 = if (trimmed_api.len == 0 or std.mem.eql(u8, trimmed_api, "1") or std.mem.eql(u8, trimmed_api, "openai-completions"))
        "openai-completions"
    else if (std.mem.eql(u8, trimmed_api, "2") or std.mem.eql(u8, trimmed_api, "openai-responses"))
        "openai-responses"
    else if (std.mem.eql(u8, trimmed_api, "3") or std.mem.eql(u8, trimmed_api, "anthropic-messages"))
        "anthropic-messages"
    else if (std.mem.eql(u8, trimmed_api, "4") or std.mem.eql(u8, trimmed_api, "google-generative-ai") or std.mem.eql(u8, trimmed_api, "gemini-generate-content") or std.mem.eql(u8, trimmed_api, "gemini"))
        "google-generative-ai"
    else {
        try writer.writeAll("Invalid API protocol selection.\n");
        try writer.flush();
        return false;
    };
    const probe_api: catalog.Api = if (std.mem.eql(u8, api_name, "openai-responses"))
        .openai_responses
    else if (std.mem.eql(u8, api_name, "anthropic-messages"))
        .anthropic_messages
    else if (std.mem.eql(u8, api_name, "google-generative-ai"))
        .gemini_generate_content
    else
        .openai_completions;

    const is_tty = try input_file.isTty(io);
    const do_probe = shouldProbeModels(opts, is_tty, env);
    const models_path = try manage.resolveModelsFilePath(a, launch_cwd, env, null);
    const endpoint_will_change = providerEndpointWillChange(a, io, models_path, provider_id, normalized_base_url);
    var discovered_models: []catalog.ModelEntry = &.{};
    var model_id: []const u8 = "";
    var secret: []const u8 = "";

    if (do_probe) {
        // Interactive discovery (or explicit `--probe-models`): prompt API key first
        // so `/models` can authenticate, then present a filterable model selector.
        secret = blk: {
            const saved = if (is_tty) try terminal.hideEcho(input_file.handle) else null;
            defer if (saved) |mode| terminal.restore(input_file.handle, mode) catch {};
            try writer.writeAll("API key (input hidden; press Enter if relay needs none): ");
            try writer.flush();
            const raw_key = (try readOnboardingLine(a, io, input_file)) orelse return false;
            try writer.writeByte('\n');
            break :blk std.mem.trim(u8, raw_key, " \t\r\n");
        };

        const probe_url = try buildModelsProbeUrl(a, normalized_base_url);
        const redacted_base = try config.redactEndpoint(a, normalized_base_url);
        const redacted_probe = try buildModelsProbeUrl(a, redacted_base);
        try writer.print("Probing {s}...\n", .{redacted_probe});
        try writer.flush();
        var discovered_valid = false;
        if (catalog.probeNativeModels(a, io, env, .{
            .provider = provider_id,
            .api = probe_api,
            .models_url = probe_url,
            .credential = secret,
            .preserve_builtin_api = false,
            .ignore_provider_cache = endpoint_will_change,
            .proxy_policy = if (opts.no_proxy) .none else .system,
        }, 5_000)) |discovered| {
            if (hasSelectableOnboardingModel(discovered)) {
                discovered_valid = true;
                discovered_models = discovered;
                model_id = (try selectOnboardingModel(io, a, input_file, writer, discovered, null)) orelse return false;
            } else {
                try writer.writeAll("Could not fetch /models (empty or invalid model list)");
            }
        } else |err| {
            try writer.print("Could not fetch /models ({s})", .{@errorName(err)});
        }

        if (!discovered_valid) {
            if (!is_tty) {
                // Scripted `--probe-models` stdin carries selector inputs (`/filter`, `1`, `all`);
                // never reinterpret them as literal model IDs when discovery fails.
                try writer.writeAll("; aborting non-interactive --probe-models setup without saving configuration.\n");
                try writer.flush();
                return error.ModelDiscoveryFailed;
            }
            try writer.writeAll("; enter model ID manually.\n");
            try writer.writeAll("Model ID (e.g. gpt-4o / claude-sonnet-4-6): ");
            try writer.flush();
            const raw_model = (try readOnboardingLine(a, io, input_file)) orelse return false;
            model_id = std.mem.trim(u8, raw_model, " \t\r\n");
            if (!isValidOnboardingModelId(model_id)) {
                try writer.writeAll("Invalid model ID (cannot be empty, contain whitespace, control/format characters, or start/end with '/').\n");
                try writer.flush();
                return false;
            }
        }
    } else {
        // Non-TTY / `--no-probe` / `ZPI_NO_MODEL_PROBE=1`: preserve the scripted
        // input contract (Model ID before API key) and perform zero network IO.
        try writer.writeAll("Model ID (e.g. gpt-4o / claude-sonnet-4-6): ");
        try writer.flush();
        const raw_model = (try readOnboardingLine(a, io, input_file)) orelse return false;
        model_id = std.mem.trim(u8, raw_model, " \t\r\n");
        if (!isValidOnboardingModelId(model_id)) {
            try writer.writeAll("Invalid model ID (cannot be empty, contain whitespace, control/format characters, or start/end with '/').\n");
            try writer.flush();
            return false;
        }

        secret = blk: {
            const saved = if (is_tty) try terminal.hideEcho(input_file.handle) else null;
            defer if (saved) |mode| terminal.restore(input_file.handle, mode) catch {};
            try writer.writeAll("API key (input hidden; press Enter if relay needs none): ");
            try writer.flush();
            const raw_key = (try readOnboardingLine(a, io, input_file)) orelse return false;
            try writer.writeByte('\n');
            break :blk std.mem.trim(u8, raw_key, " \t\r\n");
        };
    }

    var root = try manage.readJsonObjectOrEmpty(a, io, models_path);
    const provs_gop = try root.getOrPut(a, "providers");
    if (!provs_gop.found_existing or provs_gop.value_ptr.* != .object) {
        provs_gop.value_ptr.* = .{ .object = .empty };
    }
    const entry_gop = try provs_gop.value_ptr.object.getOrPut(a, provider_id);
    var endpoint_changed = false;
    if (entry_gop.found_existing and entry_gop.value_ptr.* == .object) {
        if (manage.existingProviderEndpoint(&entry_gop.value_ptr.object, provider_id)) |old_endpoint| {
            endpoint_changed = !manage.sameBaseEndpoint(a, old_endpoint, normalized_base_url);
        } else {
            endpoint_changed = true;
        }
    }
    if (!entry_gop.found_existing or entry_gop.value_ptr.* != .object) {
        entry_gop.value_ptr.* = .{ .object = .empty };
    }
    if (endpoint_changed) manage.clearEndpointBoundFields(&entry_gop.value_ptr.object);
    try entry_gop.value_ptr.object.put(a, "baseUrl", .{ .string = normalized_base_url });
    try entry_gop.value_ptr.object.put(a, "api", .{ .string = api_name });
    if (secret.len > 0) {
        // The new credential is stored in auth.json; drop any older models.json
        // apiKey so it cannot keep shadowing the new credential.
        _ = entry_gop.value_ptr.object.orderedRemove("apiKey");
    } else if (entry_gop.value_ptr.object.get("apiKey") == null) {
        try entry_gop.value_ptr.object.put(a, "apiKey", .{ .string = "local" });
    }
    const models_gop = try entry_gop.value_ptr.object.getOrPut(a, "models");
    if (!models_gop.found_existing or models_gop.value_ptr.* != .array) {
        models_gop.value_ptr.* = .{ .array = std.json.Array.init(a) };
    }
    var model_exists = false;
    for (models_gop.value_ptr.array.items) |item| {
        if (item == .object) {
            if (item.object.get("id")) |id_v| {
                if (id_v == .string and std.mem.eql(u8, id_v.string, model_id)) {
                    model_exists = true;
                    break;
                }
            }
        }
    }
    if (!model_exists) {
        var model_obj: std.json.ObjectMap = .empty;
        try model_obj.put(a, "id", .{ .string = model_id });
        try models_gop.value_ptr.array.append(.{ .object = model_obj });
    }

    // Save the new auth credential before rewriting models.json, and restore
    // the previous auth file if the models write fails, so neither store can
    // leave the other half-updated or lose the previously usable credential.
    var auth_snapshot: ?FileSnapshot = null;
    var saved_auth_path: ?[]const u8 = null;
    if (secret.len > 0) {
        const auth_path = (try oauth.authFilePath(a, env)) orelse return error.MissingHome;
        auth_snapshot = try snapshotFile(a, io, auth_path);
        saved_auth_path = try oauth.save(a, io, env, provider_id, .{
            .kind = .api_key,
            .access = secret,
            .endpoint = normalized_base_url,
        });
    }
    mcp_config.writeJsonPrivateAtomic(a, io, models_path, .{ .object = root }) catch |write_err| {
        if (auth_snapshot) |snapshot| {
            restoreFileSnapshot(io, snapshot) catch |rollback_err| {
                writer.print("Failed to write models.json ({s}); failed to roll back auth.json ({s}).\n", .{ @errorName(write_err), @errorName(rollback_err) }) catch {};
                writer.flush() catch {};
                if (saved_auth_path) |p| a.free(p);
                return rollback_err;
            };
        }
        if (saved_auth_path) |p| a.free(p);
        return write_err;
    };
    try writer.print("Saved custom provider '{s}' ({s}) to {s}\n", .{ provider_id, try config.redactEndpoint(a, normalized_base_url), models_path });
    if (saved_auth_path) |saved_path| {
        defer a.free(saved_path);
        try writer.print("Saved {s} API key to {s} (mode 0600).\n", .{ provider_id, saved_path });
    }
    if (endpoint_changed) {
        if (catalog.replaceProviderInCache(a, io, env, provider_id, discovered_models)) |_| {
            if (discovered_models.len > 0) {
                try writer.print("Cached {d} discovered model(s) for /model.\n", .{discovered_models.len});
            }
        } else |_| {}
    } else if (discovered_models.len > 0) {
        if (catalog.mergeIntoCache(a, io, env, discovered_models)) |_| {
            try writer.print("Cached {d} discovered model(s) for /model.\n", .{discovered_models.len});
        } else |_| {}
    }
    if (endpoint_changed) {
        if (secret.len > 0) {
            try writer.print("Endpoint changed for '{s}': cleared old models.json credentials and headers bound to the previous endpoint.\n", .{provider_id});
        } else {
            try writer.print("Endpoint changed for '{s}': cleared old models.json credentials and headers bound to the previous endpoint, but no API key was entered for the new endpoint. Re-run `zpi init` with an API key if the new endpoint requires authentication.\n", .{provider_id});
        }
    }

    const default_spec = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ provider_id, model_id }, 0);
    defer a.free(default_spec);
    const set_default_args = [_][:0]const u8{ "set-default", default_spec };
    try manage.runModels(io, a, launch_cwd, env, &set_default_args, writer);
    if (sandbox.detectBackend(io, .auto)) |backend| {
        try writer.print("OS sandbox: {s} (default: workspace-write + /tmp).\n", .{@tagName(backend)});
    } else |_| {
        try writer.writeAll("Warning: OS sandbox unavailable on this host (install bwrap on Linux or pass --require-sandbox to fail closed).\n");
    }
    if (explicit_init) {
        try writer.writeAll("Setup complete — run `" ++ build_options.command ++ "` to start or `" ++ build_options.command ++ " doctor` to verify.\n");
    } else {
        try writer.writeAll("Setup complete — starting Zpi...\n\n");
    }
    try writer.flush();
    return true;
}

const FileSnapshot = struct {
    path: []const u8,
    bytes: ?[]const u8,
};

fn snapshotFile(a: std.mem.Allocator, io: std.Io, path: []const u8) !FileSnapshot {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(oauth.max_auth_bytes + 1)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .{ .path = path, .bytes = null },
        error.StreamTooLong => return error.InvalidAuthFile,
        else => return err,
    };
    if (bytes.len > oauth.max_auth_bytes) return error.InvalidAuthFile;
    return .{ .path = path, .bytes = bytes };
}

fn restoreFileSnapshot(io: std.Io, snapshot: FileSnapshot) !void {
    if (snapshot.bytes) |bytes| {
        if (std.fs.path.dirname(snapshot.path)) |parent| {
            if (parent.len > 0) try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        var atomic = try std.Io.Dir.cwd().createFileAtomic(io, snapshot.path, .{
            .permissions = try @import("platform").filesystem.privatePermissions(),
            .replace = true,
        });
        defer atomic.deinit(io);
        try @import("platform").filesystem.restrictPrivate(atomic.file);
        try atomic.file.writePositionalAll(io, bytes, 0);
        try atomic.file.sync(io);
        try atomic.replace(io);
    } else {
        std.Io.Dir.cwd().deleteFile(io, snapshot.path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => {},
            else => return err,
        };
    }
}

pub const ModelApiKeyCleanup = enum {
    removed,
    unchanged,
    kept_endpoint_conflict,
    skipped_invalid_models,
};

const CredentialEndpointConflict = struct {
    existing: []const u8,
    target: []const u8,
};

fn targetSetupEndpoint(
    a: std.mem.Allocator,
    provider: []const u8,
    env: *const std.process.Environ.Map,
    use_oauth: bool,
) ![]const u8 {
    const builtin = catalog.findProvider(provider) orelse return error.ProviderNotConfigured;
    if (!use_oauth) return config.normalizeBaseUrl(a, builtin.base_url);
    const raw = if (builtin.base_url_env) |name| env.get(name) orelse builtin.base_url else builtin.base_url;
    return config.normalizeBaseUrl(a, raw);
}

/// Endpoint stored with an auth.json credential; credentials written without
/// an explicit binding belong to the provider's built-in endpoint.
fn credentialStoredEndpoint(
    a: std.mem.Allocator,
    provider: []const u8,
    cred: oauth.StoredCredential,
) ![]const u8 {
    if (cred.endpoint) |raw| return config.normalizeBaseUrl(a, raw);
    const builtin = catalog.findProvider(provider) orelse return error.ProviderNotConfigured;
    return config.normalizeBaseUrl(a, builtin.base_url);
}

pub fn setupCredentialEndpointConflict(
    a: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    provider: []const u8,
    use_oauth: bool,
) !?CredentialEndpointConflict {
    const existing = try oauth.load(a, io, env, provider);
    // Login compares the exchanged endpoint with the stored one before saving.
    if (use_oauth and std.mem.eql(u8, catalog.normalizeProviderAlias(provider), "github-copilot")) {
        if (existing) |cred| _ = try credentialStoredEndpoint(a, provider, cred);
        return null;
    }
    const target_endpoint = try targetSetupEndpoint(a, provider, env, use_oauth);
    const cred = existing orelse return null;
    const existing_endpoint = try credentialStoredEndpoint(a, provider, cred);
    if (std.mem.eql(u8, existing_endpoint, target_endpoint)) return null;
    return .{
        .existing = try config.redactEndpoint(a, existing_endpoint),
        .target = try config.redactEndpoint(a, target_endpoint),
    };
}

pub fn removeProviderModelApiKey(
    a: std.mem.Allocator,
    io: std.Io,
    launch_cwd: []const u8,
    env: *const std.process.Environ.Map,
    provider: []const u8,
) !ModelApiKeyCleanup {
    const path = try manage.resolveModelsFilePath(a, launch_cwd, env, null);
    var root = manage.readJsonObjectOrEmpty(a, io, path) catch |err| switch (err) {
        error.InvalidModelsConfig, error.InvalidModelsUtf8 => return .skipped_invalid_models,
        else => return err,
    };
    const provs_ptr = root.getPtr("providers") orelse return .unchanged;
    if (provs_ptr.* != .object) return .unchanged;
    const entry_ptr = provs_ptr.object.getPtr(provider) orelse return .unchanged;
    if (entry_ptr.* != .object) return .unchanged;
    if (entry_ptr.object.get("apiKey") == null) return .unchanged;
    const builtin = catalog.findProvider(provider) orelse return .kept_endpoint_conflict;
    const key_endpoint_raw: ?[]const u8 = blk: {
        if (entry_ptr.object.get("baseUrl")) |base| {
            break :blk if (base == .string and base.string.len > 0) base.string else null;
        }
        break :blk builtin.base_url;
    };
    const key_endpoint = if (key_endpoint_raw) |raw| config.normalizeBaseUrl(a, raw) catch null else null;
    if (key_endpoint == null) return .kept_endpoint_conflict;
    // Compare against the endpoint actually stored on the credential init just
    // saved: OAuth logins can bind an env-overridden endpoint.
    const saved_cred = (try oauth.load(a, io, env, provider)) orelse return .kept_endpoint_conflict;
    const credential_endpoint = credentialStoredEndpoint(a, provider, saved_cred) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .kept_endpoint_conflict,
    };
    if (!std.mem.eql(u8, key_endpoint.?, credential_endpoint)) return .kept_endpoint_conflict;
    if (!entry_ptr.object.orderedRemove("apiKey")) return .unchanged;
    try mcp_config.writeJsonPrivateAtomic(a, io, path, .{ .object = root });
    return .removed;
}

fn readOnboardingLine(a: std.mem.Allocator, io: std.Io, file: std.Io.File) !?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var byte: [1]u8 = undefined;
    while (out.items.len < 4096) {
        const n = file.readStreaming(io, &.{&byte}) catch return null;
        if (n == 0) {
            if (out.items.len == 0) return null;
            break;
        }
        if (byte[0] == '\n') break;
        if (byte[0] == '\r') continue;
        if (byte[0] == 0x03 or byte[0] == 0x04) return null;
        try out.append(a, byte[0]);
    }
    return try out.toOwnedSlice(a);
}

test {
    std.testing.refAllDecls(@This());
}
