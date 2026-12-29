//! Compile this Worker once and pass its directory to zpi --plugin.
const std = @import("std");
const plugin = @import("zpi_plugin_worker");

fn info(a: std.mem.Allocator, input: plugin.Input) ![]const u8 {
    const acp = input.acp orelse return "No ACP client capabilities supplied.";
    return a.print("Plugin session {s}, ID-based plan updates {s}", .{
        input.session.id, if (acp.planUpdates) "advertised" else "not advertised",
    });
}

pub fn main(init: std.process.Init) !void {
    try plugin.serve(init, &.{.{ .name = "info", .description = "Display ACP client capabilities", .run = info }});
}
