//! Autonomous `/goal` verification loop helpers for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const goal = @import("../goal.zig");
const harness_mod = @import("../harness.zig");
const Harness = harness_mod.Harness;
const SubmitResult = harness_mod.SubmitResult;

pub fn goalStatusText(self: *Harness, allocator: std.mem.Allocator) ![]u8 {
    self.goal_mutex.lockUncancelable(self.io);
    defer self.goal_mutex.unlock(self.io);
    return self.goal_record.formatStatusAlloc(allocator);
}

pub fn runGoal(self: *Harness, spec: goal.Spec, images: []const zpi.model.Image) !SubmitResult {
    if (self.runtime.running) return error.AgentBusy;
    if (self.session_mode != .default) return error.HostCommandBlockedByMode;
    const started_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();

    self.goal_mutex.lockUncancelable(self.io);
    self.goal_record.begin(self.gpa, spec) catch |err| {
        self.goal_mutex.unlock(self.io);
        return err;
    };
    self.goal_mutex.unlock(self.io);

    try self.emitEvent(.{ .goal_update = .{
        .phase = .started,
        .iteration = 0,
        .max_iterations = spec.max_iterations,
        .detail = spec.objective,
    } });

    var pending_verify_failure: ?[]u8 = null;
    defer if (pending_verify_failure) |v| self.gpa.free(v);

    var last_result: SubmitResult = .{ .handled = false, .final_text = "" };
    var iteration: usize = 1;
    while (iteration <= spec.max_iterations) : (iteration += 1) {
        self.checkExecutionBudget() catch |err| {
            finishGoalRecord(self, .failed, iteration - 1, started_ms, null, null);
            self.emitEvent(.{ .turn_error = err }) catch {};
            try self.emitEvent(.{ .goal_update = .{
                .phase = .failed,
                .iteration = iteration - 1,
                .max_iterations = spec.max_iterations,
                .detail = @errorName(err),
            } });
            return err;
        };
        if (self.runtime.cancel) |cancel| if (cancel.isCanceled()) {
            const cancel_err: anyerror = if (self.isTimedOut()) error.ExecutionTimeout else error.Canceled;
            const status: goal.Status = if (cancel_err == error.Canceled) .canceled else .failed;
            finishGoalRecord(self, status, iteration - 1, started_ms, null, null);
            if (cancel_err == error.ExecutionTimeout) self.emitEvent(.{ .turn_error = cancel_err }) catch {};
            try self.emitEvent(.{ .goal_update = .{
                .phase = if (cancel_err == error.Canceled) .canceled else .failed,
                .iteration = iteration - 1,
                .max_iterations = spec.max_iterations,
                .detail = @errorName(cancel_err),
            } });
            return cancel_err;
        };

        self.goal_mutex.lockUncancelable(self.io);
        self.goal_record.iteration = iteration;
        self.goal_mutex.unlock(self.io);

        try self.emitEvent(.{ .goal_update = .{
            .phase = .iteration_start,
            .iteration = iteration,
            .max_iterations = spec.max_iterations,
        } });

        var iter_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer iter_arena.deinit();
        const iter_alloc = iter_arena.allocator();

        const iter_prompt = if (iteration == 1)
            try goal.buildInitialPrompt(iter_alloc, spec, self.hasSubagentEnabled())
        else
            try goal.buildContinuationPrompt(iter_alloc, spec, iteration - 1, pending_verify_failure);

        if (pending_verify_failure) |v| {
            self.gpa.free(v);
            pending_verify_failure = null;
        }

        const turn_result = (if (iteration == 1 and images.len > 0)
            self.submitTextAndImagesMessage(iter_prompt, images)
        else
            self.submitPreparedMessage(.{ .role = .user, .content = &.{.{ .text = iter_prompt }} })) catch |err| {
            const status: goal.Status = if (err == error.Canceled) .canceled else .failed;
            finishGoalRecord(self, status, iteration, started_ms, null, null);
            self.emitEvent(.{ .goal_update = .{
                .phase = if (err == error.Canceled) .canceled else .failed,
                .iteration = iteration,
                .max_iterations = spec.max_iterations,
                .detail = @errorName(err),
            } }) catch {};
            return err;
        };
        last_result = turn_result;

        switch (goal.inspectResponse(turn_result.final_text)) {
            .blocked => |reason| {
                finishGoalRecord(self, .blocked, iteration, started_ms, null, reason);
                try self.emitEvent(.{ .goal_update = .{
                    .phase = .blocked,
                    .iteration = iteration,
                    .max_iterations = spec.max_iterations,
                    .detail = reason,
                } });
                return last_result;
            },
            .complete => {
                if (spec.verify_command) |verify_cmd| {
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .verifying,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                        .detail = verify_cmd,
                    } });
                    const vres = self.executeUserShell(iter_alloc, verify_cmd, self.runtime.cancel) catch |verr| {
                        const effective_verr = if (verr == error.Canceled and self.isTimedOut()) error.ExecutionTimeout else verr;
                        if (effective_verr == error.Canceled or effective_verr == error.ExecutionTimeout or effective_verr == error.CostBudgetExceeded or effective_verr == error.CapabilityDenied or effective_verr == error.PathOutsideWorkspace or effective_verr == error.SandboxWriteDenied) {
                            const st: goal.Status = if (effective_verr == error.Canceled) .canceled else .failed;
                            finishGoalRecord(self, st, iteration, started_ms, false, null);
                            if (effective_verr == error.ExecutionTimeout or effective_verr == error.CostBudgetExceeded) {
                                self.emitEvent(.{ .turn_error = effective_verr }) catch {};
                            }
                            self.emitEvent(.{ .goal_update = .{
                                .phase = if (effective_verr == error.Canceled) .canceled else .failed,
                                .iteration = iteration,
                                .max_iterations = spec.max_iterations,
                                .detail = @errorName(effective_verr),
                            } }) catch {};
                            return effective_verr;
                        }
                        const fail_text = try iter_alloc.print("Verification command error: {s}", .{@errorName(verr)});
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .verify_failed,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                            .detail = verify_cmd,
                        } });
                        if (iteration < spec.max_iterations) {
                            pending_verify_failure = try self.gpa.dupe(u8, fail_text);
                            continue;
                        }
                        finishGoalRecord(self, .verify_failed, iteration, started_ms, false, null);
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .incomplete,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                            .detail = "verification failed at max iterations",
                        } });
                        return last_result;
                    };
                    if (!vres.is_error) {
                        finishGoalRecord(self, .achieved, iteration, started_ms, true, null);
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .verify_passed,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                            .detail = verify_cmd,
                        } });
                        try self.emitEvent(.{ .goal_update = .{
                            .phase = .achieved,
                            .iteration = iteration,
                            .max_iterations = spec.max_iterations,
                        } });
                        return last_result;
                    }
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .verify_failed,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                        .detail = verify_cmd,
                    } });
                    if (iteration < spec.max_iterations) {
                        pending_verify_failure = try self.gpa.dupe(u8, vres.text);
                        continue;
                    }
                    finishGoalRecord(self, .verify_failed, iteration, started_ms, false, null);
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .incomplete,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                        .detail = "verification failed at max iterations",
                    } });
                    return last_result;
                }
                finishGoalRecord(self, .achieved, iteration, started_ms, null, null);
                try self.emitEvent(.{ .goal_update = .{
                    .phase = .achieved,
                    .iteration = iteration,
                    .max_iterations = spec.max_iterations,
                } });
                return last_result;
            },
            .incomplete => {
                if (iteration < spec.max_iterations) {
                    try self.emitEvent(.{ .goal_update = .{
                        .phase = .continuing,
                        .iteration = iteration,
                        .max_iterations = spec.max_iterations,
                    } });
                    continue;
                }
                finishGoalRecord(self, .max_iterations, iteration, started_ms, null, null);
                try self.emitEvent(.{ .goal_update = .{
                    .phase = .incomplete,
                    .iteration = iteration,
                    .max_iterations = spec.max_iterations,
                    .detail = "max iterations reached without <goal-complete/>",
                } });
                return last_result;
            },
        }
    }
    return last_result;
}

fn finishGoalRecord(
    self: *Harness,
    status: goal.Status,
    iteration: usize,
    started_ms: i64,
    verify_passed: ?bool,
    blocked_reason: ?[]const u8,
) void {
    const now_ms = std.Io.Timestamp.now(self.io, .awake).toMilliseconds();
    const elapsed: u64 = if (now_ms > started_ms) @intCast(now_ms - started_ms) else 0;
    self.goal_mutex.lockUncancelable(self.io);
    defer self.goal_mutex.unlock(self.io);
    self.goal_record.status = status;
    self.goal_record.iteration = iteration;
    self.goal_record.elapsed_ms = elapsed;
    if (verify_passed) |ok| self.goal_record.verify_passed = ok;
    if (blocked_reason) |reason| self.goal_record.setBlockedReason(self.gpa, reason);
}

test {
    std.testing.refAllDecls(@This());
}
