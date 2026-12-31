//! Unit tests for `manage`, `manage_onboarding`, and `manage_plugins`.
const std = @import("std");
const config = @import("config");
const catalog = @import("catalog");
const oauth = @import("oauth");
const settings_mod = @import("settings");
const plugin_manifest = @import("plugin_manifest");
const build_options = @import("build_options");
const manage = @import("manage.zig");
const manage_onboarding = @import("manage_onboarding.zig");
const manage_plugins = @import("manage_plugins.zig");

const max_file_bytes = manage.max_file_bytes;
const ModelApiKeyCleanup = manage_onboarding.ModelApiKeyCleanup;

const runAuth = manage.runAuth;
const runModels = manage.runModels;
const runMcp = manage.runMcp;
const runPlugin = manage.runPlugin;
const runWeb = manage.runWeb;
const runInit = manage.runInit;
const runFirstRunOnboarding = manage.runFirstRunOnboarding;
const runFirstRunOnboardingWithOptions = manage.runFirstRunOnboardingWithOptions;
const resolveAppPlugin = manage.resolveAppPlugin;
const buildAppPluginArgv = manage.buildAppPluginArgv;
const saveTheme = manage.saveTheme;
const saveSandboxExtraPath = manage.saveSandboxExtraPath;
const removeSandboxExtraPath = manage.removeSandboxExtraPath;
const saveSandboxMode = manage.saveSandboxMode;
const collectSyncTargets = manage.collectSyncTargets;
const selectOnboardingModel = manage_onboarding.selectOnboardingModel;
const setupCredentialEndpointConflict = manage_onboarding.setupCredentialEndpointConflict;
const removeProviderModelApiKey = manage_onboarding.removeProviderModelApiKey;

// -----------------------------------------------------------------------------

fn syncHeaderValue(headers: []const std.http.Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

test "auth, models, and mcp subcommands manage private JSON configs without leaking secrets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);
    try env.put("GEMINI_API_KEY", "super-secret-env-key");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    // 1. auth set --stdin stores secret privately without echoing it.
    try runAuth(std.testing.io, a, ".", &env, &.{ "set", "openai", "--stdin" }, "sk-never-echo-me\n", &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "sk-never-echo-me") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Stored provider 'openai'") != null);

    // 2. auth login opencode-go via --stdin stores in auth.json without echoing.
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{ "login", "opencode-go", "--stdin", "--no-browser" }, "ocg-secret-token\n", &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ocg-secret-token") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Logged in to 'opencode-go'") != null);

    // 3. auth set custom provider via --api-key-env + --base-url + --api.
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{ "set", "mygem", "--api-key-env", "GEMINI_API_KEY", "--base-url", "https://example.invalid/v1beta", "--api", "gemini-generate-content" }, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "$GEMINI_API_KEY") != null);

    // 4. auth status reports presence only, never secret values.
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "sk-never-echo-me") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "super-secret-env-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ocg-secret-token") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "set via env GEMINI_API_KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "$GEMINI_API_KEY: set") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "logged in via auth.json") != null);

    // 5. models set-default + list shows rich built-in catalog metadata.
    out.clearRetainingCapacity();
    try runModels(std.testing.io, a, ".", &env, &.{ "set-default", "gemini/gemini-2.5-flash" }, &out.writer);
    out.clearRetainingCapacity();
    try runModels(std.testing.io, a, ".", &env, &.{"list"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "* gemini/gemini-2.5-flash") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "openai-codex/gpt-5.3-codex") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "github-copilot/gpt-4.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "openrouter/anthropic/claude-sonnet-4.5") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "opencode-go/kimi-k2.7-code") != null);

    // 6. mcp add (stdio + remote HTTP) / list / remove round-trip.
    out.clearRetainingCapacity();
    try runMcp(std.testing.io, a, ".", &env, &.{ "add", "docs", "--", "npx", "-y", "docs-mcp" }, &out.writer);
    out.clearRetainingCapacity();
    try runMcp(std.testing.io, a, ".", &env, &.{ "add", "remote", "--url", "https://mcp-user:mcp-pass-123@mcp.example.com/mcp", "--oauth" }, &out.writer);
    out.clearRetainingCapacity();
    try runMcp(std.testing.io, a, ".", &env, &.{"list"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "docs  [user]  stdio") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "remote  [user]  http  url=https://mcp.example.com/mcp  oauth=login-required") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "mcp-user") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "mcp-pass-123") == null);
    out.clearRetainingCapacity();
    try runMcp(std.testing.io, a, ".", &env, &.{ "remove", "docs" }, &out.writer);
    try runMcp(std.testing.io, a, ".", &env, &.{ "remove", "remote" }, &out.writer);
    out.clearRetainingCapacity();
    try runMcp(std.testing.io, a, ".", &env, &.{"list"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "No MCP servers configured") != null);

    // 7. auth logout + remove clean up cleanly.
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{ "logout", "opencode-go" }, null, &out.writer);
    try runAuth(std.testing.io, a, ".", &env, &.{ "remove", "openai" }, null, &out.writer);
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "openai           not set") != null);

    // 8. --help / -h work on every subcommand (and do not hijack child args after `--`).
    for ([_][]const [:0]const u8{
        &.{ "login", "--help" },
        &.{ "login", "remote", "-h" },
        &.{ "add", "--help" },
        &.{ "remove", "--help" },
    }) |mcp_args| {
        out.clearRetainingCapacity();
        try runMcp(std.testing.io, a, ".", &env, mcp_args, &out.writer);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), build_options.command ++ " mcp login") != null);
    }
    try std.testing.expectError(error.InvalidMcpArguments, runMcp(std.testing.io, a, ".", &env, &.{ "login", "--unknown" }, &out.writer));

    out.clearRetainingCapacity();
    try runMcp(std.testing.io, a, ".", &env, &.{ "add", "with_help", "--", "echo", "--help" }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Added MCP server 'with_help'") != null);

    for ([_][]const [:0]const u8{
        &.{ "login", "--help" },
        &.{ "login", "codex", "--help" },
        &.{ "logout", "--help" },
        &.{ "set", "--help" },
        &.{ "remove", "--help" },
    }) |auth_args| {
        out.clearRetainingCapacity();
        try runAuth(std.testing.io, a, ".", &env, auth_args, null, &out.writer);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), build_options.command ++ " auth login") != null);
    }
    try std.testing.expectError(error.InvalidAuthArguments, runAuth(std.testing.io, a, ".", &env, &.{ "logout", "--unknown" }, null, &out.writer));

    out.clearRetainingCapacity();
    try runModels(std.testing.io, a, ".", &env, &.{ "set-default", "--help" }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), build_options.command ++ " models set-default") != null);

    // 9. plugin init / add / list / remove round-trip.
    const plugin_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "demo-plugin" });
    const plugin_dir_z = try a.dupeSentinel(u8, plugin_dir, 0);
    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{ "init", plugin_dir_z, "--id", "demo-plug" }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Initialized Zpi plugin 'demo-plug'") != null);

    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{ "add", plugin_dir_z }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Added plugin 'demo-plug'") != null);

    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{"list"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "demo-plug  v0.1.0") != null);

    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{ "remove", "demo-plug" }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Removed plugin 'demo-plug'") != null);

    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{"list"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "No plugins configured") != null);

    // 9b. `zpi web` when not installed returns WebPluginNotInstalled (or prints help with --help),
    // and `kind: "app"` manifests resolve + build argv with `--binary <self_exe>`.
    out.clearRetainingCapacity();
    try runWeb(std.testing.io, a, ".", &env, &.{"--help"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), build_options.command ++ " plugin install syuchua/zpi-plugins/plugins/web") != null);
    try std.testing.expectError(error.WebPluginNotInstalled, runWeb(std.testing.io, a, ".", &env, &.{}, &out.writer));

    const web_plugin_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "app-web" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, web_plugin_dir);
    const fake_bin = try std.fs.path.join(a, &.{ web_plugin_dir, "zpi-web" });
    {
        const f = try std.Io.Dir.cwd().createFile(std.testing.io, fake_bin, .{
            .permissions = @import("platform").filesystem.installedPermissions(true),
        });
        defer f.close(std.testing.io);
        try f.writeStreamingAll(std.testing.io, "#!/bin/sh\nexit 0\n");
    }
    const web_manifest_path = try std.fs.path.join(a, &.{ web_plugin_dir, "zpi-plugin.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = web_manifest_path,
        .data = "{\"manifestVersion\":1,\"apiMajor\":1,\"id\":\"web\",\"version\":\"0.1.0\",\"kind\":\"app\",\"runtime\":\"executable\",\"entry\":\"./zpi-web\"}",
    });
    const web_plugin_dir_z = try a.dupeSentinel(u8, web_plugin_dir, 0);
    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{ "add", web_plugin_dir_z }, &out.writer);
    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{"list"}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "kind=app") != null);

    const resolved_web = (try resolveAppPlugin(std.testing.io, a, ".", &env, "web")).?;
    try std.testing.expectEqual(plugin_manifest.Kind.app, resolved_web.kind);
    const web_argv = try buildAppPluginArgv(a, resolved_web, "/usr/local/bin/zpi", &.{ "--workspace", "/repo", "--edit" });
    try std.testing.expectEqual(@as(usize, 6), web_argv.len);
    try std.testing.expectEqualStrings("--binary", web_argv[1]);
    try std.testing.expectEqualStrings("/usr/local/bin/zpi", web_argv[2]);
    try std.testing.expectEqualStrings("--workspace", web_argv[3]);
    try std.testing.expectEqualStrings("--edit", web_argv[5]);
    out.clearRetainingCapacity();
    try runPlugin(std.testing.io, a, ".", &env, &.{ "remove", "web" }, &out.writer);

    // 10. saveSandboxExtraPath / removeSandboxExtraPath round-trip in settings.json.
    const saved_r = try saveSandboxExtraPath(a, std.testing.io, ".", &env, false, "/Users/demo/docs");
    defer a.free(saved_r);
    const saved_w = try saveSandboxExtraPath(a, std.testing.io, ".", &env, true, "/Users/demo/out");
    defer a.free(saved_w);
    const loaded_s = try settings_mod.load(a, std.testing.io, ".", &env);
    try std.testing.expectEqual(@as(usize, 1), loaded_s.sandbox_extra_read_paths.len);
    try std.testing.expectEqualStrings("/Users/demo/docs", loaded_s.sandbox_extra_read_paths[0]);
    try std.testing.expectEqual(@as(usize, 1), loaded_s.sandbox_extra_write_paths.len);
    try std.testing.expectEqualStrings("/Users/demo/out", loaded_s.sandbox_extra_write_paths[0]);

    const rem = try removeSandboxExtraPath(a, std.testing.io, ".", &env, "/Users/demo/docs");
    defer a.free(rem.settings_path);
    try std.testing.expect(rem.removed);
    const loaded_after = try settings_mod.load(a, std.testing.io, ".", &env);
    try std.testing.expectEqual(@as(usize, 0), loaded_after.sandbox_extra_read_paths.len);
    try std.testing.expectEqual(@as(usize, 1), loaded_after.sandbox_extra_write_paths.len);
}

test "auth status and model sync reject unsafe provider identifiers without echoing them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);
    const models_path = try std.fs.path.join(std.testing.allocator, &.{ agent_dir, "models.json" });
    defer std.testing.allocator.free(models_path);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    // Valid identifiers are accepted and listed.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data = "{\"providers\":{\"my-relay_1.2\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"models\":[{\"id\":\"models/gpt-4o-mini\"}]}}}",
    });
    try runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "my-relay_1.2") != null);
    const targets = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    var found_custom = false;
    for (targets) |target| {
        if (std.mem.eql(u8, target.provider, "my-relay_1.2")) found_custom = true;
    }
    try std.testing.expect(found_custom);

    // Provider names with control/BiDi/format characters fail with InvalidModelsConfig.
    const bad_names = [_][]const u8{ "bad\\u202ename", "bad\\u200ename", "bad\\u200fname", "bad\\u061cname", "bad\\u206aname", "bad\\u009bname" };
    for (bad_names) |escaped| {
        const raw = try std.fmt.allocPrint(a, "{{\"providers\":{{\"{s}\":{{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"models\":[{{\"id\":\"m\"}}]}}}}}}", .{escaped});
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = models_path, .data = raw });

        out.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidModelsConfig, runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "bad") == null);
        try std.testing.expectEqual(@as(usize, 0), out.written().len);

        out.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidModelsConfig, runModels(std.testing.io, a, ".", &env, &.{ "sync", "--no-models-dev" }, &out.writer));
        try std.testing.expectEqual(@as(usize, 0), out.written().len);

        out.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidModelsConfig, runModels(std.testing.io, a, ".", &env, &.{"list"}, &out.writer));
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "bad") == null);
        try std.testing.expectError(error.InvalidModelsConfig, collectSyncTargets(a, std.testing.io, ".", &env, null, null));
    }

    // A safe models.json with an unsafe settings default provider is rejected before printing it.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data = "{\"providers\":{\"p\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"models\":[{\"id\":\"m\"}]}}}",
    });
    const settings_path = try std.fs.path.join(a, &.{ agent_dir, "settings.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = settings_path, .data = "{\"defaultProvider\":\"evil\\u202eprovider\"}" });
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidSettings, runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "evil") == null);
    try std.testing.expectEqual(@as(usize, 0), out.written().len);

    // An unsafe auth.json MCP key is not echoed.
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = settings_path, .data = "{}" });
    const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = auth_path, .data = "{\"mcp:evil\\u200ename\":{\"type\":\"api_key\",\"key\":\"sk-redacted\"}}" });
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "evil") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "sk-redacted") == null);

    // set-default rejects control/format characters in model ids.
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidModelsArguments, runModels(std.testing.io, a, ".", &env, &.{ "set-default", "p/bad\u{202e}id" }, &out.writer));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    out.clearRetainingCapacity();
    try runModels(std.testing.io, a, ".", &env, &.{ "set-default", "p/models/gpt-4o-mini" }, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "p/models/gpt-4o-mini") != null);
}

test "auth status and model sync apply and validate ZPI_MODELS_JSON" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);
    try env.put("ENVONLY_KEY", "env-only-secret-value");
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"envonly\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"apiKey\":\"$ENVONLY_KEY\",\"models\":[{\"id\":\"m\"}]},\"openai\":{\"baseUrl\":\"http://127.0.0.1:2/v1\",\"apiKey\":\"$ENVONLY_KEY\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    try runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer);
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "envonly") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "$ENVONLY_KEY: set") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "env-only-secret-value") == null);

    const targets = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    var saw_envonly = false;
    var saw_openai = false;
    for (targets) |target| {
        if (std.mem.eql(u8, target.provider, "envonly")) {
            saw_envonly = true;
            try std.testing.expectEqualStrings("env-only-secret-value", target.credential);
            try std.testing.expectEqualStrings("http://127.0.0.1:1/v1/models", target.models_url);
        }
        if (std.mem.eql(u8, target.provider, "openai")) {
            saw_openai = true;
            try std.testing.expectEqualStrings("http://127.0.0.1:2/v1/models", target.models_url);
            try std.testing.expectEqualStrings("env-only-secret-value", target.credential);
        }
    }
    try std.testing.expect(saw_envonly and saw_openai);

    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"bad\\u202ename\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"apiKey\":\"marker-secret\",\"models\":[{\"id\":\"m\"}]}}}");
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidModelsEnvJson, runAuth(std.testing.io, a, ".", &env, &.{"status"}, null, &out.writer));
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
    try std.testing.expectError(error.InvalidModelsEnvJson, runModels(std.testing.io, a, ".", &env, &.{ "sync", "--no-models-dev" }, &out.writer));
    try std.testing.expectError(error.InvalidModelsEnvJson, collectSyncTargets(a, std.testing.io, ".", &env, null, null));
}

test "model sync credentials follow the effective endpoint and source binding" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("OPENAI_API_KEY", "env-key");

    // Env key bound to the built-in endpoint is dropped when inline config retargets the provider.
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"openai\":{\"baseUrl\":\"http://127.0.0.1:7/v1\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");
    const no_cred = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    for (no_cred) |target| try std.testing.expect(!std.mem.eql(u8, target.provider, "openai"));

    // Inline config supplying its own key for the new endpoint syncs with that key.
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"openai\":{\"baseUrl\":\"http://127.0.0.1:7/v1\",\"apiKey\":\"inline-key\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");
    const inline_targets = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    var saw_inline = false;
    for (inline_targets) |target| {
        if (std.mem.eql(u8, target.provider, "openai")) {
            saw_inline = true;
            try std.testing.expectEqualStrings("http://127.0.0.1:7/v1/models", target.models_url);
            try std.testing.expectEqualStrings("inline-key", target.credential);
        }
    }
    try std.testing.expect(saw_inline);

    // Env base URL and env key are one source and sync together.
    _ = env.swapRemove("ZPI_MODELS_JSON");
    try env.put("OPENAI_BASE_URL", "http://127.0.0.1:8/v1");
    const env_pair = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    var saw_env = false;
    for (env_pair) |target| {
        if (std.mem.eql(u8, target.provider, "openai")) {
            saw_env = true;
            try std.testing.expectEqualStrings("http://127.0.0.1:8/v1/models", target.models_url);
            try std.testing.expectEqualStrings("env-key", target.credential);
        }
    }
    try std.testing.expect(saw_env);

    // auth.json credentials follow their stored endpoint binding.
    _ = env.swapRemove("OPENAI_BASE_URL");
    _ = env.swapRemove("OPENAI_API_KEY");
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"bound-key","endpoint":"http://127.0.0.1:9/v1"}}
    });
    try env.put("ZPI_AUTH_FILE", auth_path);
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"openai\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");
    const bound = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    var saw_bound = false;
    for (bound) |target| {
        if (std.mem.eql(u8, target.provider, "openai")) {
            saw_bound = true;
            try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/models", target.models_url);
            try std.testing.expectEqualStrings("bound-key", target.credential);
        }
    }
    try std.testing.expect(saw_bound);

    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"openai\":{\"baseUrl\":\"http://127.0.0.1:10/v1\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");
    const mismatched = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    for (mismatched) |target| try std.testing.expect(!std.mem.eql(u8, target.provider, "openai"));
}

test "custom provider onboarding stores normalized base URL and binds auth endpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers.txt",
        .data = "7\ncustomrelay\nHTTP://127.0.0.1:9/v1/\n1\ninit-model\ninit-secret-key\n",
    });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "init-secret-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved custom provider 'customrelay' (http://127.0.0.1:9/v1)") != null);

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    const models_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    const models_parsed = try std.json.parseFromSlice(std.json.Value, a, models_text, .{});
    const provider_obj = models_parsed.value.object.get("providers").?.object.get("customrelay").?.object;
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", provider_obj.get("baseUrl").?.string);

    const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
    const auth_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, auth_path, a, .limited(64 * 1024));
    const auth_parsed = try std.json.parseFromSlice(std.json.Value, a, auth_text, .{});
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", auth_parsed.value.object.get("customrelay").?.object.get("endpoint").?.string);

    // The stored credential resolves for actual requests to the saved endpoint.
    const selection = try config.load(a, std.testing.io, &env, .{
        .provider = "customrelay",
        .model = "init-model",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", selection.endpoint);
    try std.testing.expectEqualStrings("init-secret-key", selection.api_key);
}

test "repeated init replaces stale models.json apiKey with saved auth credential" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const models_path = try std.fs.path.join(std.testing.allocator, &.{ agent_dir, "models.json" });
    defer std.testing.allocator.free(models_path);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data =
        \\{"providers":{
        \\  "customrelay":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"fixture-old","models":[{"id":"init-model"}]},
        \\  "openai":{"apiKey":"fixture-openai"}
        \\}}
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers.txt",
        .data = "7\ncustomrelay\nhttp://127.0.0.1:9/v1\n1\ninit-model\nnew-custom-key\n1\nnew-openai-key\n",
    });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fixture-old") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "fixture-openai") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-custom-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-openai-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved custom provider 'customrelay'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved openai API key") != null);

    const models_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    const models_parsed = try std.json.parseFromSlice(std.json.Value, a, models_text, .{});
    const providers = models_parsed.value.object.get("providers").?.object;
    try std.testing.expect(providers.get("customrelay").?.object.get("apiKey") == null);
    try std.testing.expect(providers.get("openai").?.object.get("apiKey") == null);

    const custom_selection = try config.load(a, std.testing.io, &env, .{
        .provider = "customrelay",
        .model = "init-model",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("new-custom-key", custom_selection.api_key);
    const openai_selection = try config.load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-5",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("new-openai-key", openai_selection.api_key);
}

test "custom init clears endpoint-bound credentials and headers when base url changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data =
        \\{"providers":{"relay":{
        \\  "api":"openai-completions",
        \\  "baseUrl":"http://127.0.0.1:9/v1",
        \\  "apiKey":"old-relay-key",
        \\  "headers":{"Authorization":"Bearer provider-secret","X-Provider":"old"},
        \\  "models":[
        \\    {"id":"m","headers":{"X-Model":"old-model-header"}},
        \\    {"id":"pinned","baseUrl":"http://127.0.0.1:11/v1","headers":{"X-Pinned-Model":"pinned-model-header"}}
        \\  ],
        \\  "modelOverrides":{
        \\    "m":{"headers":{"X-Override":"old-override-header"}},
        \\    "pinned":{"headers":{"X-Pinned-Override":"pinned-override-header"}}
        \\  }
        \\}}}
        ,
    });
    const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = auth_path,
        .data = "{\"relay\":{\"type\":\"api_key\",\"key\":\"old-auth-key\",\"endpoint\":\"http://127.0.0.1:9/v1\"}}\n",
    });

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers.txt",
        .data = "7\nrelay\nhttp://127.0.0.1:10/v1\n1\nm\n\n",
    });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Endpoint changed for 'relay'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "no API key was entered") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "old-relay-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "old-auth-key") == null);

    const models_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    const models_parsed = try std.json.parseFromSlice(std.json.Value, a, models_text, .{});
    const relay = models_parsed.value.object.get("providers").?.object.get("relay").?.object;
    try std.testing.expectEqualStrings("http://127.0.0.1:10/v1", relay.get("baseUrl").?.string);
    try std.testing.expect(relay.get("apiKey") == null or !std.mem.eql(u8, relay.get("apiKey").?.string, "old-relay-key"));
    try std.testing.expect(relay.get("headers") == null);
    const models_arr = relay.get("models").?.array;
    try std.testing.expect(models_arr.items[0].object.get("headers") == null);
    try std.testing.expect(models_arr.items[1].object.get("headers") != null);
    const overrides = relay.get("modelOverrides").?.object;
    try std.testing.expect(overrides.get("m").?.object.get("headers") == null);
    try std.testing.expect(overrides.get("pinned").?.object.get("headers") != null);

    const selection = try config.load(a, std.testing.io, &env, .{
        .provider = "relay",
        .model = "m",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:10/v1", selection.base_endpoint);
    try std.testing.expect(!std.mem.eql(u8, selection.api_key, "old-relay-key"));
    try std.testing.expect(!std.mem.eql(u8, selection.api_key, "old-auth-key"));
    try std.testing.expectEqual(@as(usize, 0), selection.headers.len);

    const pinned_selection = try config.load(a, std.testing.io, &env, .{
        .provider = "relay",
        .model = "pinned",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:11/v1", pinned_selection.base_endpoint);
    try std.testing.expectEqualStrings("pinned-model-header", syncHeaderValue(pinned_selection.headers, "x-pinned-model").?);
    try std.testing.expectEqualStrings("pinned-override-header", syncHeaderValue(pinned_selection.headers, "x-pinned-override").?);
    try std.testing.expect(syncHeaderValue(pinned_selection.headers, "x-model") == null);

    const targets = try collectSyncTargets(a, std.testing.io, ".", &env, null, null);
    var saw_relay = false;
    for (targets) |target| {
        if (!std.mem.eql(u8, target.provider, "relay")) continue;
        saw_relay = true;
        try std.testing.expectEqualStrings("http://127.0.0.1:10/v1/models", target.models_url);
        try std.testing.expect(!std.mem.eql(u8, target.credential, "old-relay-key"));
        try std.testing.expect(syncHeaderValue(target.extra_headers, "authorization") == null);
        try std.testing.expect(syncHeaderValue(target.extra_headers, "x-provider") == null);
    }
    try std.testing.expect(saw_relay);
}

test "custom init keeps same-endpoint credentials and headers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data = "{\"providers\":{\"same\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:9/v1\",\"apiKey\":\"keep-same-key\",\"headers\":{\"X-Same\":\"provider\"},\"models\":[{\"id\":\"m\",\"headers\":{\"X-Model-Same\":\"model\"}}],\"modelOverrides\":{\"m\":{\"headers\":{\"X-Override-Same\":\"override\"}}}}}}\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_keep.txt",
        .data = "7\nsame\nHTTP://127.0.0.1:9/v1/\n1\nm\n\n",
    });
    const keep_input = try tmp.dir.openFile(std.testing.io, "answers_keep.txt", .{});
    defer keep_input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, keep_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Endpoint changed") == null);

    const kept = try config.load(a, std.testing.io, &env, .{
        .provider = "same",
        .model = "m",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("keep-same-key", kept.api_key);
    try std.testing.expectEqualStrings("provider", syncHeaderValue(kept.headers, "x-same").?);
    try std.testing.expectEqualStrings("model", syncHeaderValue(kept.headers, "x-model-same").?);
    try std.testing.expectEqualStrings("override", syncHeaderValue(kept.headers, "x-override-same").?);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_new.txt",
        .data = "7\nsame\nhttp://127.0.0.1:9/v1\n1\nm\nnew-same-key\n",
    });
    const new_input = try tmp.dir.openFile(std.testing.io, "answers_new.txt", .{});
    defer new_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try runInit(std.testing.io, a, ".", &env, new_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Endpoint changed") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-same-key") == null);

    const replaced = try config.load(a, std.testing.io, &env, .{
        .provider = "same",
        .model = "m",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("new-same-key", replaced.api_key);
    try std.testing.expectEqualStrings("provider", syncHeaderValue(replaced.headers, "x-same").?);
    try std.testing.expectEqualStrings("model", syncHeaderValue(replaced.headers, "x-model-same").?);
    try std.testing.expectEqualStrings("override", syncHeaderValue(replaced.headers, "x-override-same").?);
}

test "custom init keeps old models credential when auth save fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    const original_models = "{\"providers\":{\"relay\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:9/v1\",\"apiKey\":\"old-relay-key\",\"models\":[{\"id\":\"m\"}]}}}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = models_path, .data = original_models });
    const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = auth_path, .data = "{broken" });

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers.txt",
        .data = "7\nrelay\nhttp://127.0.0.1:10/v1\n1\nm\nnew-relay-key\n",
    });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expectError(error.InvalidAuthFile, runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-relay-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "old-relay-key") == null);

    const models_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    try std.testing.expectEqualStrings(original_models, models_after);
    const auth_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, auth_path, a, .limited(4096));
    try std.testing.expectEqualStrings("{broken", auth_after);
    const kept = try config.load(a, std.testing.io, &env, .{
        .provider = "relay",
        .model = "m",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", kept.base_endpoint);
    try std.testing.expectEqualStrings("old-relay-key", kept.api_key);
}

test "custom init restores previous auth when models write fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
    const original_auth = "{\"relay\":{\"type\":\"api_key\",\"key\":\"old-auth-key\",\"endpoint\":\"http://127.0.0.1:9/v1\"}}\n";
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = auth_path, .data = original_auth });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "blocker", .data = "not a directory" });
    const blocked_models = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/blocker/models.json", .{tmp.sub_path});
    try env.put("ZPI_MODELS_FILE", blocked_models);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers.txt",
        .data = "7\nrelay\nhttp://127.0.0.1:10/v1\n1\nm\nnew-relay-key\n",
    });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    var failure: ?anyerror = null;
    runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer) catch |err| {
        failure = err;
    };
    try std.testing.expect(failure != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-relay-key") == null);

    const auth_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, auth_path, a, .limited(64 * 1024));
    try std.testing.expectEqualStrings(original_auth, auth_after);
    const cred = (try oauth.load(a, std.testing.io, &env, "relay")).?;
    try std.testing.expectEqualStrings("old-auth-key", cred.access);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", cred.endpoint.?);
}

test "built-in init keeps custom-endpoint models apiKey on endpoint conflict" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data = "{\"providers\":{\"openai\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:9/v1\",\"apiKey\":\"old-openai-key\",\"headers\":{\"X-OpenAI-Old\":\"old\"}}}}\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers.txt", .data = "1\nnew-openai-key\n" });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved openai API key") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Kept existing models.json apiKey for 'openai'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-openai-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "old-openai-key") == null);

    const models_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    const models_parsed = try std.json.parseFromSlice(std.json.Value, a, models_text, .{});
    const openai = models_parsed.value.object.get("providers").?.object.get("openai").?.object;
    try std.testing.expectEqualStrings("old-openai-key", openai.get("apiKey").?.string);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", openai.get("baseUrl").?.string);
    try std.testing.expect(openai.get("headers") != null);
    const auth_cred = (try oauth.load(a, std.testing.io, &env, "openai")).?;
    try std.testing.expectEqualStrings("new-openai-key", auth_cred.access);

    const selection = try config.load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-5",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", selection.base_endpoint);
    try std.testing.expectEqualStrings("old-openai-key", selection.api_key);
    try std.testing.expectEqualStrings("old", syncHeaderValue(selection.headers, "x-openai-old").?);
}

test "built-in init degrades when models.json cannot be read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = models_path, .data = "{not valid json" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers.txt", .data = "1\nsaved-openai-key\n" });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved openai API key") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Warning: models.json could not be read or is invalid") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "saved-openai-key") == null);
    const models_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(4096));
    try std.testing.expectEqualStrings("{not valid json", models_after);
    const cred = (try oauth.load(a, std.testing.io, &env, "openai")).?;
    try std.testing.expectEqualStrings("saved-openai-key", cred.access);
    const settings_path = try std.fs.path.join(a, &.{ agent_dir, "settings.json" });
    const settings_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, settings_path, a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, settings_text, "gpt-5") != null);

    // Oversized models.json (stream limit) follows the same degraded path.
    const big_agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent-big" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, big_agent_dir);
    try env.put("PI_CODING_AGENT_DIR", big_agent_dir);
    const big_models_path = try std.fs.path.join(a, &.{ big_agent_dir, "models.json" });
    const big_bytes = try std.testing.allocator.alloc(u8, max_file_bytes + 1);
    defer std.testing.allocator.free(big_bytes);
    @memset(big_bytes, ' ');
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = big_models_path, .data = big_bytes });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers_big.txt", .data = "1\nbig-openai-key\n" });
    const big_input = try tmp.dir.openFile(std.testing.io, "answers_big.txt", .{});
    defer big_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try runInit(std.testing.io, a, ".", &env, big_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Warning: models.json could not be read or is invalid") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "big-openai-key") == null);
    const big_cred = (try oauth.load(a, std.testing.io, &env, "openai")).?;
    try std.testing.expectEqualStrings("big-openai-key", big_cred.access);
}

test "built-in init cleanup compares stored OAuth credential endpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });

    // OAuth login binds the env-overridden endpoint. A models.json apiKey on
    // the built-in endpoint must be kept so the pinned endpoint stays usable.
    try env.put("ANTHROPIC_BASE_URL", "http://127.0.0.1:9/v1");
    _ = try oauth.save(a, std.testing.io, &env, "anthropic", .{
        .kind = .oauth,
        .access = "oauth-custom-token",
        .refresh = "oauth-refresh",
        .expires = 4102444800,
        .endpoint = env.get("ANTHROPIC_BASE_URL"),
    });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data = "{\"providers\":{\"anthropic\":{\"api\":\"anthropic-messages\",\"baseUrl\":\"https://api.anthropic.com/v1\",\"apiKey\":\"old-official-key\",\"models\":[{\"id\":\"claude-sonnet-4-5\"}]}}}",
    });
    try std.testing.expectEqual(
        ModelApiKeyCleanup.kept_endpoint_conflict,
        try removeProviderModelApiKey(a, std.testing.io, ".", &env, "anthropic"),
    );
    const kept_models = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, kept_models, "old-official-key") != null);
    const official = try config.load(a, std.testing.io, &env, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-5",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1", official.base_endpoint);
    try std.testing.expectEqualStrings("old-official-key", official.api_key);

    // Same endpoint: the stored OAuth credential serves the pinned endpoint,
    // so the stale models.json key is removed.
    try env.put("ANTHROPIC_BASE_URL", "http://127.0.0.1:10/v1");
    _ = try oauth.save(a, std.testing.io, &env, "anthropic", .{
        .kind = .oauth,
        .access = "oauth-same-token",
        .refresh = "oauth-same-refresh",
        .expires = 4102444800,
        .endpoint = env.get("ANTHROPIC_BASE_URL"),
    });
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{
        .sub_path = models_path,
        .data = "{\"providers\":{\"anthropic\":{\"api\":\"anthropic-messages\",\"baseUrl\":\"http://127.0.0.1:10/v1\",\"apiKey\":\"old-same-key\",\"models\":[{\"id\":\"claude-sonnet-4-5\"}]}}}",
    });
    try std.testing.expectEqual(
        ModelApiKeyCleanup.removed,
        try removeProviderModelApiKey(a, std.testing.io, ".", &env, "anthropic"),
    );
    const same = try config.load(a, std.testing.io, &env, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-5",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:10/v1", same.base_endpoint);
    try std.testing.expectEqualStrings("oauth-same-token", same.api_key);
}

test "built-in init preserves custom-endpoint auth credential across repeated init" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);
    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });

    // First init: custom provider named openai with a custom endpoint stores
    // the key only in auth.json and leaves no models.json apiKey.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_custom.txt",
        .data = "7\nopenai\nhttp://127.0.0.1:9/v1\n1\ninit-model\ncustom-openai-key\n",
    });
    const custom_input = try tmp.dir.openFile(std.testing.io, "answers_custom.txt", .{});
    defer custom_input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, custom_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved custom provider 'openai'") != null);
    const first = try config.load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "init-model",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", first.base_endpoint);
    try std.testing.expectEqualStrings("custom-openai-key", first.api_key);

    // Second init: built-in OpenAI targets the official endpoint. It must not
    // overwrite the credential bound to the custom endpoint.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_builtin.txt",
        .data = "1\nnew-openai-key\n",
    });
    const builtin_input = try tmp.dir.openFile(std.testing.io, "answers_builtin.txt", .{});
    defer builtin_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try runInit(std.testing.io, a, ".", &env, builtin_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Kept existing auth.json credential for 'openai'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup canceled.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved openai API key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup complete") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "custom-openai-key") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "new-openai-key") == null);

    const kept_cred = (try oauth.load(a, std.testing.io, &env, "openai")).?;
    try std.testing.expectEqualStrings("custom-openai-key", kept_cred.access);
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", kept_cred.endpoint.?);
    const final = try config.load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "init-model",
        .models_file = models_path,
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", final.base_endpoint);
    try std.testing.expectEqualStrings("custom-openai-key", final.api_key);

    // Same endpoint: overwriting the stored credential proceeds normally.
    const same_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent-same" });
    try std.Io.Dir.cwd().createDirPath(std.testing.io, same_dir);
    try env.put("PI_CODING_AGENT_DIR", same_dir);
    const same_models_path = try std.fs.path.join(a, &.{ same_dir, "models.json" });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_same_custom.txt",
        .data = "7\nopenai\nhttps://api.openai.com/v1\n1\nsame-model\nold-same-endpoint-key\n",
    });
    const same_custom_input = try tmp.dir.openFile(std.testing.io, "answers_same_custom.txt", .{});
    defer same_custom_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try runInit(std.testing.io, a, ".", &env, same_custom_input, &.{}, &out.writer);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_same_builtin.txt",
        .data = "1\nreplacement-openai-key\n",
    });
    const same_builtin_input = try tmp.dir.openFile(std.testing.io, "answers_same_builtin.txt", .{});
    defer same_builtin_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try runInit(std.testing.io, a, ".", &env, same_builtin_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Kept existing auth.json credential") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved openai API key") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup complete") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "replacement-openai-key") == null);
    const replaced_cred = (try oauth.load(a, std.testing.io, &env, "openai")).?;
    try std.testing.expectEqualStrings("replacement-openai-key", replaced_cred.access);
    try std.testing.expectEqualStrings("https://api.openai.com/v1", replaced_cred.endpoint.?);
    const replaced = try config.load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "same-model",
        .models_file = same_models_path,
    });
    try std.testing.expectEqualStrings("https://api.openai.com/v1", replaced.base_endpoint);
    try std.testing.expectEqualStrings("replacement-openai-key", replaced.api_key);
}

test "built-in init blocks OAuth login when stored credential has another endpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);
    _ = env.swapRemove("ANTHROPIC_BASE_URL");

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const custom_endpoint = "http://127.0.0.1:9/v1";
    _ = try oauth.save(a, std.testing.io, &env, "anthropic", .{
        .kind = .oauth,
        .access = "oauth-custom-token",
        .refresh = "oauth-refresh",
        .expires = 4102444800,
        .endpoint = custom_endpoint,
    });

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers.txt", .data = "2\n2\n" });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Kept existing auth.json credential for 'anthropic'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup canceled.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "oauth-custom-token") == null);

    const kept = (try oauth.load(a, std.testing.io, &env, "anthropic")).?;
    try std.testing.expectEqualStrings("oauth-custom-token", kept.access);
    try std.testing.expectEqualStrings(custom_endpoint, kept.endpoint.?);

    // OAuth target endpoint follows the provider's env override.
    try env.put("ANTHROPIC_BASE_URL", custom_endpoint);
    try std.testing.expect((try setupCredentialEndpointConflict(a, std.testing.io, &env, "anthropic", true)) == null);
    try env.put("ANTHROPIC_BASE_URL", "http://127.0.0.1:10/v1");
    const conflict = (try setupCredentialEndpointConflict(a, std.testing.io, &env, "anthropic", true)).?;
    try std.testing.expectEqualStrings(custom_endpoint, conflict.existing);
    try std.testing.expectEqualStrings("http://127.0.0.1:10/v1", conflict.target);
}

test "built-in init stops on invalid endpoint bindings and preserves stored credential" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const existing_endpoint = "http://127.0.0.1:9/v1";
    _ = try oauth.save(a, std.testing.io, &env, "anthropic", .{
        .kind = .oauth,
        .access = "existing-oauth-token",
        .refresh = "existing-refresh-token",
        .expires = 4102444800,
        .endpoint = existing_endpoint,
    });
    try env.put("ANTHROPIC_BASE_URL", "http://127.0.0.1:10/v1?token=leaked-env-secret");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers_invalid_env.txt", .data = "2\n2\n" });
    const invalid_env_input = try tmp.dir.openFile(std.testing.io, "answers_invalid_env.txt", .{});
    defer invalid_env_input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expectError(error.InvalidBaseUrl, runInit(std.testing.io, a, ".", &env, invalid_env_input, &.{}, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "leaked-env-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "existing-oauth-token") == null);
    const kept = (try oauth.load(a, std.testing.io, &env, "anthropic")).?;
    try std.testing.expectEqualStrings("existing-oauth-token", kept.access);
    try std.testing.expectEqualStrings(existing_endpoint, kept.endpoint.?);

    // A stored credential whose endpoint cannot be normalized also stops setup.
    _ = try oauth.save(a, std.testing.io, &env, "anthropic", .{
        .kind = .oauth,
        .access = "corrupt-endpoint-token",
        .refresh = "corrupt-refresh-token",
        .expires = 4102444800,
        .endpoint = "not-a-url",
    });
    _ = env.swapRemove("ANTHROPIC_BASE_URL");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers_invalid_stored.txt", .data = "2\n2\n" });
    const invalid_stored_input = try tmp.dir.openFile(std.testing.io, "answers_invalid_stored.txt", .{});
    defer invalid_stored_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidBaseUrl, runInit(std.testing.io, a, ".", &env, invalid_stored_input, &.{}, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "corrupt-endpoint-token") == null);
    const kept_corrupt = (try oauth.load(a, std.testing.io, &env, "anthropic")).?;
    try std.testing.expectEqualStrings("corrupt-endpoint-token", kept_corrupt.access);
    try std.testing.expectEqualStrings("not-a-url", kept_corrupt.endpoint.?);

    // Without an existing credential an invalid target still stops before login.
    try std.testing.expect(try oauth.remove(a, std.testing.io, &env, "anthropic"));
    try env.put("ANTHROPIC_BASE_URL", "ftp://127.0.0.1/v1");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers_invalid_new.txt", .data = "2\n2\n" });
    const invalid_new_input = try tmp.dir.openFile(std.testing.io, "answers_invalid_new.txt", .{});
    defer invalid_new_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try std.testing.expectError(error.InvalidBaseUrl, runInit(std.testing.io, a, ".", &env, invalid_new_input, &.{}, &out.writer));
    try std.testing.expect((try oauth.load(a, std.testing.io, &env, "anthropic")) == null);
}

test "init conflict message and custom provider output redact URL userinfo" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    _ = try oauth.save(a, std.testing.io, &env, "anthropic", .{
        .kind = .oauth,
        .access = "bound-access-token",
        .refresh = "bound-refresh-token",
        .expires = 4102444800,
        .endpoint = "https://bound-user:bound-pass-123@existing.example/v1",
    });
    try env.put("ANTHROPIC_BASE_URL", "https://target-user:target-pass-123@target.example/v1");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "answers.txt", .data = "2\n2\n" });
    const input = try tmp.dir.openFile(std.testing.io, "answers.txt", .{});
    defer input.close(std.testing.io);
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(std.testing.io, a, ".", &env, input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Kept existing auth.json credential for 'anthropic'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Setup canceled.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "https://existing.example/v1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "https://target.example/v1") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "bound-user") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "bound-pass-123") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "target-user") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "target-pass-123") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "bound-access-token") == null);

    const conflict = (try setupCredentialEndpointConflict(a, std.testing.io, &env, "anthropic", true)).?;
    try std.testing.expectEqualStrings("https://existing.example/v1", conflict.existing);
    try std.testing.expectEqualStrings("https://target.example/v1", conflict.target);

    const custom_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent-custom" });
    defer std.testing.allocator.free(custom_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, custom_dir);
    try env.put("PI_CODING_AGENT_DIR", custom_dir);
    _ = env.swapRemove("ANTHROPIC_BASE_URL");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "answers_custom.txt",
        .data = "7\nrelay\nhttps://relay-user:relay-pass-123@127.0.0.1:9/v1\n1\nrelay-model\nrelay-api-key-secret\n",
    });
    const custom_input = try tmp.dir.openFile(std.testing.io, "answers_custom.txt", .{});
    defer custom_input.close(std.testing.io);
    out.clearRetainingCapacity();
    try runInit(std.testing.io, a, ".", &env, custom_input, &.{}, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Saved custom provider 'relay' (https://127.0.0.1:9/v1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "relay-user") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "relay-pass-123") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "relay-api-key-secret") == null);
    const models_path = try std.fs.path.join(a, &.{ custom_dir, "models.json" });
    const models_text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, models_path, a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, models_text, "relay-user:relay-pass-123@127.0.0.1:9/v1") != null);
}

test "auth login refuses to replace a credential bound to another endpoint" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    defer std.testing.allocator.free(agent_dir);
    try std.Io.Dir.cwd().createDirPath(std.testing.io, agent_dir);

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const existing_endpoint = "http://127.0.0.1:9/v1";
    _ = try oauth.save(a, std.testing.io, &env, "opencode-go", .{
        .kind = .api_key,
        .access = "existing-opencode-token",
        .endpoint = existing_endpoint,
    });
    try env.put("OPENCODE_GO_BASE_URL", "http://127.0.0.1:10/v1");
    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try std.testing.expectError(error.CredentialEndpointConflict, runAuth(std.testing.io, a, ".", &env, &.{ "login", "opencode-go", "--code", "replacement-opencode-token" }, null, &out.writer));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Kept existing auth.json credential for 'opencode-go'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "existing-opencode-token") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "replacement-opencode-token") == null);
    const kept = (try oauth.load(a, std.testing.io, &env, "opencode-go")).?;
    try std.testing.expectEqualStrings("existing-opencode-token", kept.access);
    try std.testing.expectEqualStrings(existing_endpoint, kept.endpoint.?);

    const same_spelling = "HTTP://127.0.0.1:9/v1/";
    try env.put("OPENCODE_GO_BASE_URL", same_spelling);
    out.clearRetainingCapacity();
    try runAuth(std.testing.io, a, ".", &env, &.{ "login", "opencode-go", "--code", "same-endpoint-token" }, null, &out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Logged in to 'opencode-go'") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "same-endpoint-token") == null);
    const replaced = (try oauth.load(a, std.testing.io, &env, "opencode-go")).?;
    try std.testing.expectEqualStrings("same-endpoint-token", replaced.access);
    try std.testing.expectEqualStrings(same_spelling, replaced.endpoint.?);
}

test "model sync uses provider endpoint and credentials when models override baseUrl" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{
        \\  "split":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"provider-key","headers":{"X-Provider":"provider"},"models":[{"id":"m1","baseUrl":"http://127.0.0.1:5/v1","headers":{"X-Model":"model"}}]},
        \\  "openai":{"api":"openai-completions","baseUrl":"http://127.0.0.1:8/v1","apiKey":"builtin-key","headers":{"X-Builtin":"builtin"},"models":[{"id":"gpt-4o-mini","baseUrl":"http://127.0.0.1:6/v1","headers":{"X-Builtin-Model":"model"}}]}
        \\}}
    });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path);

    const targets = try collectSyncTargets(a, std.testing.io, ".", &env, path, null);
    var saw_split = false;
    var saw_openai = false;
    for (targets) |target| {
        if (std.mem.eql(u8, target.provider, "split")) {
            saw_split = true;
            try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/models", target.models_url);
            try std.testing.expectEqualStrings("provider-key", target.credential);
            try std.testing.expectEqualStrings("provider", syncHeaderValue(target.extra_headers, "x-provider").?);
            try std.testing.expect(syncHeaderValue(target.extra_headers, "x-model") == null);
        }
        if (std.mem.eql(u8, target.provider, "openai")) {
            saw_openai = true;
            try std.testing.expectEqualStrings("http://127.0.0.1:8/v1/models", target.models_url);
            try std.testing.expectEqualStrings("builtin-key", target.credential);
            try std.testing.expectEqualStrings("builtin", syncHeaderValue(target.extra_headers, "x-builtin").?);
            try std.testing.expect(syncHeaderValue(target.extra_headers, "x-builtin-model") == null);
        }
    }
    try std.testing.expect(saw_split and saw_openai);
}

test "model sync skips unresolved credentials and filters targets before resolution" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 17 * 1024);
    @memset(big, 'x');
    const models_json_text = try std.fmt.allocPrint(a,
        \\{{"providers":{{
        \\  "sync-a":{{"api":"openai-completions","baseUrl":"http://127.0.0.1:1/v1","apiKey":"key-a","models":[{{"id":"m"}}]}},
        \\  "sync-b":{{"api":"openai-completions","baseUrl":"http://127.0.0.1:2/v1","apiKey":"$ZPI_SYNC_UNSET_KEY","models":[{{"id":"m"}}]}},
        \\  "sync-c":{{"api":"openai-completions","baseUrl":"http://127.0.0.1:3/v1","apiKey":"bad\ncredential","models":[{{"id":"m"}}]}},
        \\  "sync-d":{{"api":"openai-completions","baseUrl":"http://127.0.0.1:4/v1","headers":{{"X-Big":"{s}"}},"models":[{{"id":"m"}}]}},
        \\  "sync-e":{{"api":"openai-completions","baseUrl":"http://127.0.0.1:5/v1","apiKey":"key-e","models":[{{"id":"m"}}]}}
        \\}}}}
    , .{big});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = models_json_text });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", path);

    // Best-effort unfiltered sync skips providers whose credentials cannot resolve.
    const targets = try collectSyncTargets(a, std.testing.io, ".", &env, path, null);
    var saw_a = false;
    var saw_e = false;
    for (targets) |target| {
        if (std.mem.eql(u8, target.provider, "sync-a")) saw_a = true;
        if (std.mem.eql(u8, target.provider, "sync-e")) saw_e = true;
        try std.testing.expect(!std.mem.eql(u8, target.provider, "sync-b"));
        try std.testing.expect(!std.mem.eql(u8, target.provider, "sync-c"));
        try std.testing.expect(!std.mem.eql(u8, target.provider, "sync-d"));
    }
    try std.testing.expect(saw_a and saw_e);

    // Filtering happens before resolving credentials, so a missing env key on
    // an unrelated provider cannot fail the requested provider's sync.
    const filtered = try collectSyncTargets(a, std.testing.io, ".", &env, path, "sync-a");
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqualStrings("sync-a", filtered[0].provider);
    try std.testing.expectEqualStrings("key-a", filtered[0].credential);

    const filtered_e = try collectSyncTargets(a, std.testing.io, ".", &env, path, "sync-e");
    try std.testing.expectEqual(@as(usize, 1), filtered_e.len);
    try std.testing.expectEqualStrings("sync-e", filtered_e[0].provider);
    try std.testing.expectEqualStrings("key-e", filtered_e[0].credential);
}

test "custom provider init auto-probes /models, supports /filter selection, and caches discovered models" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const State = struct {
        saw_bearer: std.atomic.Value(bool) = .init(false),
    };
    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        state: *State,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                if (std.mem.eql(u8, req.head.target, "/v1/models")) {
                    var headers = req.iterateHeaders();
                    while (headers.next()) |h| {
                        if (std.ascii.eqlIgnoreCase(h.name, "authorization") and std.mem.eql(u8, h.value, "Bearer probe-secret-123")) {
                            ctx.state.saw_bearer.store(true, .monotonic);
                        }
                    }
                    req.respond(
                        \\{"data":[{"id":"gpt-4o"},{"id":"claude-sonnet-4-6"},{"id":"local-llama-3"}]}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                }
            }
        }
    };

    var state: State = .{};
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .state = &state, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        thread.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    try std.Io.Dir.cwd().createDirPath(io, agent_dir);
    var env = std.process.Environ.Map.init(a);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const answers = try std.fmt.allocPrint(
        a,
        "7\nproberelay\nhttp://127.0.0.1:{d}/v1\n1\nprobe-secret-123\n/sonnet\n1\n",
        .{port},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "answers.txt", .data = answers });
    const input = try tmp.dir.openFile(io, "answers.txt", .{});
    defer input.close(io);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    try runInit(io, a, ".", &env, input, &.{ "--probe-models", "--no-proxy" }, &out.writer);

    try std.testing.expect(state.saw_bearer.load(.monotonic));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "probe-secret-123") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Discovered 3 model(s):") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Filtered models (1/3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "200k") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Cached 3 discovered model(s) for /model.") != null);

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    const models_text = try std.Io.Dir.cwd().readFileAlloc(io, models_path, a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, models_text, "claude-sonnet-4-6") != null);

    const cached = catalog.loadCache(a, io, &env);
    try std.testing.expectEqual(@as(usize, 3), cached.len);
    var saw_sonnet = false;
    for (cached) |entry| {
        if (std.mem.eql(u8, entry.provider, "proberelay") and std.mem.eql(u8, entry.id, "claude-sonnet-4-6")) {
            saw_sonnet = true;
            try std.testing.expectEqual(@as(u32, 200_000), entry.context_window);
            try std.testing.expectApproxEqAbs(@as(f64, 3.0), entry.cost.?.input, 0.001);
            try std.testing.expect(entry.reasoning);
            try std.testing.expect(entry.vision);
        }
    }
    try std.testing.expect(saw_sonnet);
}

test "selectOnboardingModel skips unsafe IDs, bounds numeric selection to shown rows, and reveals all > 64 models" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var entries: std.ArrayList(catalog.ModelEntry) = .empty;
    // Inject one unsafe model ID plus 70 valid models.
    try entries.append(a, .{ .provider = "relay", .id = "bad\nid", .api = .openai_completions });
    for (1..71) |idx| {
        try entries.append(a, .{
            .provider = "relay",
            .id = try std.fmt.allocPrint(a, "model-{d:0>3}", .{idx}),
            .api = .openai_completions,
        });
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Typing "all" expands past 64 so row 70 ("model-070") becomes selectable.
    try tmp.dir.writeFile(io, .{ .sub_path = "choices.txt", .data = "all\n70\n" });
    const input = try tmp.dir.openFile(io, "choices.txt", .{});
    defer input.close(io);

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();
    const picked = (try selectOnboardingModel(io, a, input, &out.writer, entries.items, null)).?;
    try std.testing.expectEqualStrings("model-070", picked);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Discovered 70 model(s):") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "'all' to show all 70") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "70) model-070") != null);

    // Out-of-range numeric selection (20 when only 1..15 are shown) is rejected and re-prompted
    // rather than indexing hidden entries or saving "20" as a model ID.
    try tmp.dir.writeFile(io, .{ .sub_path = "hidden_idx.txt", .data = "20\n2\n" });
    const hidden_input = try tmp.dir.openFile(io, "hidden_idx.txt", .{});
    defer hidden_input.close(io);
    out.clearRetainingCapacity();
    const hidden_picked = (try selectOnboardingModel(io, a, hidden_input, &out.writer, entries.items, null)).?;
    try std.testing.expectEqualStrings("model-002", hidden_picked);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "Selection out of range (1-15)") != null);
}

test "built-in openai probe cached via mergeIntoCache preserves gpt-5 responses API in config.load" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                req.respond("{\"data\":[{\"id\":\"gpt-5\"},{\"id\":\"gpt-4o\"}]}", .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                }) catch {};
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        thread.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    try std.Io.Dir.cwd().createDirPath(io, agent_dir);
    var env = std.process.Environ.Map.init(a);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);
    try env.put("OPENAI_API_KEY", "sk-test-openai");

    const probe_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/models", .{port});
    const discovered = try catalog.probeNativeModels(a, io, &env, .{
        .provider = "openai",
        .api = .openai_completions,
        .models_url = probe_url,
        .credential = "sk-test-openai",
        .preserve_builtin_api = true,
        .proxy_policy = .none,
    }, 3_000);
    _ = try catalog.mergeIntoCache(a, io, &env, discovered);

    const gpt5_sel = try config.load(a, io, &env, .{ .provider = "openai", .model = "gpt-5" });
    try std.testing.expectEqual(config.Api.openai_responses, gpt5_sel.api);
    const gpt4o_sel = try config.load(a, io, &env, .{ .provider = "openai", .model = "gpt-4o" });
    try std.testing.expectEqual(config.Api.openai_completions, gpt4o_sel.api);
}

test "scripted init --probe-models fails closed on failed discovery, rejects unroutable model IDs, and invalidates stale cache on endpoint change" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 1. Failed scripted `--probe-models` must NOT treat `/sonnet` as a literal model ID or save any config.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
        try std.Io.Dir.cwd().createDirPath(io, agent_dir);
        var env = std.process.Environ.Map.init(a);
        try env.put("PI_CODING_AGENT_DIR", agent_dir);

        // Bind and immediately close an ephemeral listener to get a guaranteed refused loopback port.
        const dead_addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var dead_srv = try dead_addr.listen(io, .{ .reuse_address = true });
        const dead_port = dead_srv.socket.address.getPort();
        dead_srv.deinit(io);

        const answers = try std.fmt.allocPrint(
            a,
            "7\nfailrelay\nhttp://127.0.0.1:{d}/v1\n1\nsecret-key\n/sonnet\n1\n",
            .{dead_port},
        );
        try tmp.dir.writeFile(io, .{ .sub_path = "answers.txt", .data = answers });
        const input = try tmp.dir.openFile(io, "answers.txt", .{});
        defer input.close(io);

        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try std.testing.expectError(error.ModelDiscoveryFailed, runInit(io, a, ".", &env, input, &.{ "--probe-models", "--no-proxy" }, &out.writer));

        const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
        const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
        const settings_path = try std.fs.path.join(a, &.{ agent_dir, "settings.json" });
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, models_path, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, auth_path, .{}));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, settings_path, .{}));
    }

    // 2. selectOnboardingModel drops IDs violating config.validateModelId (whitespace, leading/trailing '/')
    //    and rejects unroutable literal inputs.
    {
        const entries = [_]catalog.ModelEntry{
            .{ .provider = "relay", .id = "local model", .api = .openai_completions },
            .{ .provider = "relay", .id = "/leading", .api = .openai_completions },
            .{ .provider = "relay", .id = "trailing/", .api = .openai_completions },
            .{ .provider = "relay", .id = "valid/model-1", .api = .openai_completions },
        };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "choices.txt", .data = "bad model\ntrailing/\n1\n" });
        const input = try tmp.dir.openFile(io, "choices.txt", .{});
        defer input.close(io);
        var out: std.Io.Writer.Allocating = .init(a);
        defer out.deinit();
        const picked = (try selectOnboardingModel(io, a, input, &out.writer, &entries, null)).?;
        try std.testing.expectEqualStrings("valid/model-1", picked);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Discovered 1 model(s):") != null);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "Invalid selection or model ID") != null);
    }

    // 3. Re-running init for the same custom provider with a new baseUrl purges stale cached models
    //    and ignores old endpoint-specific cached limits while keeping unrelated providers intact.
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var server = try addr.listen(io, .{ .reuse_address = true });
        defer server.deinit(io);
        const port = server.socket.address.getPort();
        var stop_flag = std.atomic.Value(bool).init(false);

        const ServerCtx = struct {
            srv: *std.Io.net.Server,
            io: std.Io,
            stop: *std.atomic.Value(bool),
            fn run(ctx: @This()) void {
                while (!ctx.stop.load(.acquire)) {
                    var stream = ctx.srv.accept(ctx.io) catch return;
                    defer stream.close(ctx.io);
                    if (ctx.stop.load(.acquire)) return;
                    var rbuf: [4096]u8 = undefined;
                    var wbuf: [4096]u8 = undefined;
                    var reader = stream.reader(ctx.io, &rbuf);
                    var writer = stream.writer(ctx.io, &wbuf);
                    var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                    var req = http_server.receiveHead() catch continue;
                    if (std.mem.eql(u8, req.head.target, "/ep1/models")) {
                        req.respond(
                            \\{"data":[{"id":"stale-only-model"},{"id":"gpt-5","context_length":64000,"max_output_tokens":4096}]}
                        , .{
                            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                        }) catch {};
                    } else {
                        req.respond(
                            \\{"data":[{"id":"gpt-5"}]}
                        , .{
                            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                        }) catch {};
                    }
                }
            }
        };

        const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .stop = &stop_flag }});
        defer {
            stop_flag.store(true, .release);
            const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
            if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
            thread.join();
        }

        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
        try std.Io.Dir.cwd().createDirPath(io, agent_dir);
        var env = std.process.Environ.Map.init(a);
        try env.put("PI_CODING_AGENT_DIR", agent_dir);

        // Seed an unrelated provider in cache.
        _ = try catalog.mergeIntoCache(a, io, &env, &.{.{
            .provider = "other-relay",
            .id = "keep-me",
            .api = .openai_completions,
            .context_window = 100_000,
            .max_tokens = 8_192,
        }});

        // First setup on /ep1 caches stale-only-model and custom 64k limits for gpt-5.
        const ans1 = try std.fmt.allocPrint(a, "7\nswitchrelay\nhttp://127.0.0.1:{d}/ep1\n1\nkey1\n2\n", .{port});
        try tmp.dir.writeFile(io, .{ .sub_path = "a1.txt", .data = ans1 });
        const in1 = try tmp.dir.openFile(io, "a1.txt", .{});
        defer in1.close(io);
        var out1: std.Io.Writer.Allocating = .init(a);
        defer out1.deinit();
        try runInit(io, a, ".", &env, in1, &.{ "--probe-models", "--no-proxy" }, &out1.writer);

        // Second setup on /ep2 changes baseUrl: stale-only-model must vanish, gpt-5 must NOT keep /ep1's 64k,
        // and other-relay/keep-me must remain cached.
        const ans2 = try std.fmt.allocPrint(a, "7\nswitchrelay\nhttp://127.0.0.1:{d}/ep2\n1\nkey2\n1\n", .{port});
        try tmp.dir.writeFile(io, .{ .sub_path = "a2.txt", .data = ans2 });
        const in2 = try tmp.dir.openFile(io, "a2.txt", .{});
        defer in2.close(io);
        var out2: std.Io.Writer.Allocating = .init(a);
        defer out2.deinit();
        try runInit(io, a, ".", &env, in2, &.{ "--probe-models", "--no-proxy" }, &out2.writer);

        const final_cache = catalog.loadCache(a, io, &env);
        var saw_stale = false;
        var saw_other = false;
        var gpt5_ctx: u32 = 0;
        for (final_cache) |entry| {
            if (std.mem.eql(u8, entry.provider, "switchrelay") and std.mem.eql(u8, entry.id, "stale-only-model")) saw_stale = true;
            if (std.mem.eql(u8, entry.provider, "other-relay") and std.mem.eql(u8, entry.id, "keep-me")) saw_other = true;
            if (std.mem.eql(u8, entry.provider, "switchrelay") and std.mem.eql(u8, entry.id, "gpt-5")) gpt5_ctx = entry.context_window;
        }
        try std.testing.expect(!saw_stale);
        try std.testing.expect(saw_other);
        try std.testing.expectEqual(@as(u32, 400_000), gpt5_ctx);
    }
}

test "auth set --base-url clears endpoint-bound credentials and headers on endpoint change" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const agent_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "agent" });
    try std.Io.Dir.cwd().createDirPath(io, agent_dir);
    var env = std.process.Environ.Map.init(a);
    try env.put("PI_CODING_AGENT_DIR", agent_dir);

    const models_path = try std.fs.path.join(a, &.{ agent_dir, "models.json" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = models_path,
        .data =
        \\{
        \\  "providers": {
        \\    "myrelay": {
        \\      "baseUrl": "https://old.example.test/v1",
        \\      "apiKey": "sk-old-secret",
        \\      "headers": {"X-Old": "secret-hdr"},
        \\      "api": "openai-completions",
        \\      "models": [
        \\        {"id": "unpinned-model", "headers": {"X-Model": "drop-me"}},
        \\        {"id": "pinned-model", "baseUrl": "https://pinned.example.test/v1", "headers": {"X-Pinned": "keep-me"}}
        \\      ],
        \\      "modelOverrides": {
        \\        "unpinned-model": {"headers": {"X-Ovr": "drop-ovr"}},
        \\        "pinned-model": {"headers": {"X-Pinned-Ovr": "keep-ovr"}}
        \\      }
        \\    }
        \\  }
        \\}
        ,
    });
    _ = try catalog.mergeIntoCache(a, io, &env, &.{.{
        .provider = "myrelay",
        .id = "old-discovered",
        .api = .openai_completions,
        .context_window = 64_000,
        .max_tokens = 4_096,
    }});

    var out: std.Io.Writer.Allocating = .init(a);
    defer out.deinit();

    // 1. Same normalized endpoint (trailing slash only) preserves credentials and headers.
    try runAuth(io, a, ".", &env, &.{ "set", "myrelay", "--base-url", "https://old.example.test/v1/" }, null, &out.writer);
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, models_path, a, .limited(64 * 1024));
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        const entry = parsed.value.object.get("providers").?.object.get("myrelay").?.object;
        try std.testing.expectEqualStrings("sk-old-secret", entry.get("apiKey").?.string);
        try std.testing.expect(entry.get("headers") != null);
    }

    // 2. Changing endpoint clears provider apiKey/headers, unpinned model/override headers, and custom provider cache,
    //    while preserving pinned model/override headers.
    out.clearRetainingCapacity();
    try runAuth(io, a, ".", &env, &.{ "set", "myrelay", "--base-url", "https://new.example.test/v1" }, null, &out.writer);
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, models_path, a, .limited(64 * 1024));
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        const entry = parsed.value.object.get("providers").?.object.get("myrelay").?.object;
        try std.testing.expectEqualStrings("https://new.example.test/v1", entry.get("baseUrl").?.string);
        try std.testing.expect(entry.get("apiKey") == null);
        try std.testing.expect(entry.get("headers") == null);
        const models_arr = entry.get("models").?.array.items;
        try std.testing.expect(models_arr[0].object.get("headers") == null);
        try std.testing.expect(models_arr[1].object.get("headers") != null);
        const overrides = entry.get("modelOverrides").?.object;
        try std.testing.expect(overrides.get("unpinned-model").?.object.get("headers") == null);
        try std.testing.expect(overrides.get("pinned-model").?.object.get("headers") != null);

        const cached = catalog.loadCache(a, io, &env);
        for (cached) |c| try std.testing.expect(!std.mem.eql(u8, c.provider, "myrelay"));
    }

    // 3. Passing the default models.json explicitly via --models-file also invalidates the default cache,
    //    while passing a separate isolated --models-file does not touch the default cache.
    _ = try catalog.mergeIntoCache(a, io, &env, &.{.{
        .provider = "myrelay",
        .id = "explicit-flag-stale",
        .api = .openai_completions,
        .context_window = 64_000,
        .max_tokens = 4_096,
    }});
    const models_path_z = try a.allocSentinel(u8, models_path.len, 0);
    @memcpy(models_path_z, models_path);
    out.clearRetainingCapacity();
    try runAuth(io, a, ".", &env, &.{ "set", "myrelay", "--models-file", models_path_z, "--base-url", "https://third.example.test/v1", "--api-key-env", "NEW_RELAY_KEY" }, null, &out.writer);
    {
        const raw = try std.Io.Dir.cwd().readFileAlloc(io, models_path, a, .limited(64 * 1024));
        const parsed = try std.json.parseFromSlice(std.json.Value, a, raw, .{});
        const entry = parsed.value.object.get("providers").?.object.get("myrelay").?.object;
        try std.testing.expectEqualStrings("https://third.example.test/v1", entry.get("baseUrl").?.string);
        try std.testing.expectEqualStrings("$NEW_RELAY_KEY", entry.get("apiKey").?.string);
        const cached = catalog.loadCache(a, io, &env);
        for (cached) |c| try std.testing.expect(!std.mem.eql(u8, c.provider, "myrelay"));
    }

    _ = try catalog.mergeIntoCache(a, io, &env, &.{.{
        .provider = "myrelay",
        .id = "keep-when-isolated-file",
        .api = .openai_completions,
        .context_window = 64_000,
        .max_tokens = 4_096,
    }});
    const isolated_models_path = try std.fs.path.join(a, &.{ agent_dir, "other-models.json" });
    const isolated_models_path_z = try a.allocSentinel(u8, isolated_models_path.len, 0);
    @memcpy(isolated_models_path_z, isolated_models_path);
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = isolated_models_path,
        .data = "{\"providers\":{\"myrelay\":{\"baseUrl\":\"https://isolated-old.example.test/v1\",\"apiKey\":\"sk-iso\"}}}",
    });
    out.clearRetainingCapacity();
    try runAuth(io, a, ".", &env, &.{ "set", "myrelay", "--models-file", isolated_models_path_z, "--base-url", "https://isolated-new.example.test/v1" }, null, &out.writer);
    {
        const cached = catalog.loadCache(a, io, &env);
        var saw_kept = false;
        for (cached) |c| {
            if (std.mem.eql(u8, c.provider, "myrelay") and std.mem.eql(u8, c.id, "keep-when-isolated-file")) saw_kept = true;
        }
        try std.testing.expect(saw_kept);
    }

    // 4. Legacy endpointless auth.json credential (including explicit "endpoint": null)
    //    for a custom provider is bound to the previous baseUrl before switching endpoints,
    //    never mutated from an isolated --models-file, and fails closed when ambiguous.
    const auth_path = try std.fs.path.join(a, &.{ agent_dir, "auth.json" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = auth_path,
        .data = "{\"myrelay\":{\"type\":\"api_key\",\"key\":\"sk-legacy-auth\",\"endpoint\":null}}",
    });
    // Isolated --models-file with a different endpoint must fail closed without binding shared auth.json.
    out.clearRetainingCapacity();
    try std.testing.expectError(
        error.CredentialEndpointConflict,
        runAuth(io, a, ".", &env, &.{ "set", "myrelay", "--models-file", isolated_models_path_z, "--base-url", "https://isolated-third.example.test/v1" }, null, &out.writer),
    );
    {
        const still_unbound = (try oauth.load(a, io, &env, "myrelay")).?;
        try std.testing.expect(still_unbound.endpoint == null);
    }

    // Default models.json binds the legacy credential (even with "endpoint": null) to the old URL.
    out.clearRetainingCapacity();
    try runAuth(io, a, ".", &env, &.{ "set", "myrelay", "--base-url", "https://fourth.example.test/v1" }, null, &out.writer);
    {
        const bound_cred = (try oauth.load(a, io, &env, "myrelay")).?;
        try std.testing.expect(bound_cred.endpoint != null);
        try std.testing.expectEqualStrings("https://third.example.test/v1", bound_cred.endpoint.?);
    }

    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = auth_path,
        .data = "{\"orphanrelay\":{\"type\":\"api_key\",\"key\":\"sk-orphan-legacy\"}}",
    });
    out.clearRetainingCapacity();
    try std.testing.expectError(
        error.CredentialEndpointConflict,
        runAuth(io, a, ".", &env, &.{ "set", "orphanrelay", "--base-url", "https://untrusted.example.test/v1" }, null, &out.writer),
    );
}
