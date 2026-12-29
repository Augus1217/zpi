# ACP v1 Agent SDK for Zig 0.17.0

`acp_sdk` implements the Agent side of [ACP v1](https://agentclientprotocol.com/protocol/v1/overview) over newline-delimited JSON-RPC 2.0. It uses only the Zig standard library. A separate Zpi adapter connects the protocol to a Harness.

## Use the protocol library

Import the module from a source dependency on Zpi.

```zig
const dep = b.dependency("zpi", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("acp_sdk", dep.module("acp_sdk"));
```

For the standalone SDK archive, keep `root.zig`, `schema.zig` and `permissions.zig` together. Use `root.zig` as the module root. The following handler illustrates dispatch for a host that has no session implementation yet.

```zig
const sdk = @import("acp_sdk");

pub fn onMessage(_: *@This(), conn: *sdk.Connection, message: sdk.Message) !void {
    switch (message) {
        .request => |req| try conn.rpcError(req.id, -32601, "Method not found"),
        .notification => {},
        .response => {},
    }
}
```

Initialize a `Connection` with an allocator, `std.Io`, a writer and agent information. Use `serve(reader, handler)` for streams or `dispatch(frame, handler)` for one complete message. The connection handles version negotiation. Missing IDs identify notifications. An explicit null ID still belongs to a request. Copy borrowed data before handing it to another thread. Use one reader and join workers before releasing the streams.

Use `sdk.schema` for typed updates, `conn.request` for outbound requests and `sdk.permissions.Registry` to correlate permission decisions with the offered options. The host supplies locking, cancellation and deadlines. File and terminal access remain host responsibilities.

## Use Zpi as the Agent

An embedding application can import `acp`, `harness` and `zpi` from a Zpi source checkout. Create a dedicated Harness with `.cancel_token = interrupt.cancel()`, explicit `.plugin_paths` and `.external_plugin_sessions = true`. Call `acp.serve(h, &interrupt, reader, writer, options)` and destroy the Harness before the interrupt. The options set agent identity, interactive permission limits and approval timeout.

Zpi accepts text and resource links. The adapter preserves links as references without opening them. It sends full checklist snapshots, using ID-based plan operations only when advertised. Session cost is cumulative when known. Per-turn token counts have moved from the nonstandard `result.usage` to `result._meta["zpiagent.com/usage"]`. Consumers supporting older Zpi builds can fall back to the old field.

## Add a command to an existing editor

Use the [Zig Worker helper](../zpi-plugin-sdk/README.md#zig-executable-workers) or JS/TS SDK. The Worker runs in its own process and cannot replace the handshake, write ACP frames or grant permissions. From a source checkout, run

```sh
zig build install acp-example
./zig-out/bin/zpi --mode acp --plugin "$PWD/zig-out/plugins/acp-example"
```

In the editor set the executable to `zpi` and use four arguments, `--mode`, `acp`, `--plugin` and the absolute plugin directory. Start in the project directory or pass `--cwd /absolute/project`. Send `/plugin:acp-example:info` in a new session to check the plugin session ID and the editor's support for ID-based plans. The command requires no model request.

Only explicitly selected trusted Workers are loaded. Repeat `--plugin PATH` to add more. The settings plugin list is ignored. Plugin commands are hidden and blocked in Plan mode. Restart to change plugins. `/reload` only refreshes the active model and credentials.

See the [runtime contract and tests](../../docs/spec/zpi-acp-sdk.md). Run `zig test packages/zpi-acp-sdk/root.zig` to test the protocol library alone.
