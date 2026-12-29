# `@zpi/plugin-sdk`

Authoring helpers for JS/TS plugins and standalone Zig command Workers (API v1).

- Plain `.mjs` plugins run on **Node 20+**.
- Native `.mts` TypeScript plugins run directly without a build step on **Node 22.18+ / 24+**.
- Manifest format is validated by [`docs/spec/zpi-plugin-manifest.schema.json`](../../docs/spec/zpi-plugin-manifest.schema.json).

## Quickstart

```sh
zpi plugin init ./my-plugin --ts
zpi plugin add ./my-plugin
```

For ACP, explicitly pass `zpi --mode acp --plugin /absolute/path/to/my-plugin`. The settings list is ignored. In a command handler, `ctx.acp?.planUpdates` tells you whether the editor advertised ID-based plan operations. Basic checklists still work without this flag. [Client flags](../../docs/spec/zpi-plugin-protocol.md#optional-acp-command-context) are optional and grant no permissions.

Or author directly using `@zpi/plugin-sdk`:

```ts
import { definePlugin } from '@zpi/plugin-sdk';

export default definePlugin((api) => {
  api.tool({
    name: 'echo',
    description: 'Echo a message',
    parameters: {
      type: 'object',
      properties: { text: { type: 'string' } },
      required: ['text'],
      additionalProperties: false,
    },
    run: ({ text }) => ({ text: String(text) }),
  });

  api.on('turn_end', (event, ctx) => {
    // Observe completed turns without blocking the main agent
    void event.hasToolCalls;
    void ctx.session.cwd;
  });
});
```

## Zig executable Workers

The [Zig 0.17 command helper](zig/worker.zig) implements Worker v1 with the standard library. It works with TUI and ACP. The host owns the editor connection. In a source dependency build, add the module with

```zig
const dep = b.dependency("zpi", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zpi_plugin_worker", dep.module("zpi_plugin_worker"));
```

The standalone SDK archive also contains `packages/zpi-plugin-sdk/zig/worker.zig` as a self-contained module. Example command

```zig
const std = @import("std");
const plugin = @import("zpi_plugin_worker");

fn echo(_: std.mem.Allocator, input: plugin.Input) ![]const u8 {
    return input.arguments;
}

pub fn main(init: std.process.Init) !void {
    try plugin.serve(init, &.{.{ .name = "echo", .description = "Echo locally", .run = echo }});
}
```

Place the compiled executable next to a `zpi-plugin.json` manifest in a trusted directory.

```json
{"manifestVersion":1,"id":"demo","apiMajor":1,"version":"0.1.0","runtime":"executable","entry":"demo"}
```

Launch Zpi with `--plugin /absolute/plugin-directory` and enter `/plugin:demo:echo hello`. See [the ACP example](../../examples/zpi-acp-plugin.zig) for the optional `input.acp` flags.

The helper supports short synchronous commands. The input and arena live for one call. Return up to 50 KiB of valid UTF-8. The host can stop waiting and isolate a timed-out worker. For live progress, cooperative cancellation, tools or hooks, use JS/TS or implement the [Worker protocol](../../docs/spec/zpi-plugin-protocol.md). In ACP, `ctx.progress(text)` updates an editor tool card. The final command result is a separate text message.
