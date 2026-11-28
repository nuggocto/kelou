const std = @import("std");
const timer_mod = @import("timer.zig");

const Durations = timer_mod.Durations;
const Phase = timer_mod.Phase;
const State = timer_mod.State;
const Timer = timer_mod.Timer;

/// Distinct task identifier backed by SQLite's 64-bit rowid.
pub const TaskId = enum(i64) { _ };

pub const Snapshot = struct {
    timer: Timer,
    current: ?TaskId,
};

pub const Action = union(enum) {
    switch_task: TaskId,
    mark_done: TaskId,
    toggle,
    space,
    start_focus,
    start_break,
    stop,
    delete_task: TaskId,
};

/// Resolves Space into a core timer action: starts focus when idle, expired,
/// or on a break; pauses or resumes an active focus interval.
pub fn resolveSpace(state: State) Action {
    return switch (state) {
        .idle, .focus_expired, .rest_running, .rest_paused, .rest_expired => .start_focus,
        .focus_running, .focus_paused => .toggle,
    };
}

pub const TaskEffect = union(enum) {
    mark_done: TaskId,
    delete: TaskId,
};

pub const Change = struct {
    snapshot: Snapshot,
    task_effect: ?TaskEffect = null,
};

pub const Refusal = enum {
    stop_focus_first,
    no_current_task,
};

pub const Outcome = union(enum) {
    changed: Change,
    no_op,
    refused: Refusal,
};

pub fn decide(
    snapshot: Snapshot,
    durations: Durations,
    action: Action,
    now_ms: i64,
) Outcome {
    timer_mod.assertValidTimer(snapshot.timer);
    if (isFocusTimer(snapshot.timer)) {
        std.debug.assert(snapshot.current != null);
    }

    const state = timer_mod.stateAt(snapshot.timer, now_ms);
    const resolved = if (action == .space) resolveSpace(state) else action;

    return switch (resolved) {
        // resolveSpace only returns .start_focus or .toggle.
        .space => unreachable,
        .switch_task => |target_id| {
            if (snapshot.current == target_id) return .no_op;

            return switch (state) {
                .idle, .rest_running, .rest_paused => .{ .changed = .{
                    .snapshot = .{
                        .timer = snapshot.timer,
                        .current = target_id,
                    },
                } },
                .focus_running, .focus_paused => .{ .refused = .stop_focus_first },
                .focus_expired, .rest_expired => .{ .changed = .{
                    .snapshot = .{
                        .timer = .idle,
                        .current = target_id,
                    },
                } },
            };
        },

        .mark_done => |target_id| {
            if (snapshot.current != target_id) {
                return .{ .changed = .{
                    .snapshot = snapshot,
                    .task_effect = .{ .mark_done = target_id },
                } };
            }

            return switch (state) {
                .idle, .focus_running, .focus_paused, .focus_expired, .rest_expired => .{
                    .changed = .{
                        .snapshot = .{
                            .timer = .idle,
                            .current = null,
                        },
                        .task_effect = .{ .mark_done = target_id },
                    },
                },
                .rest_running, .rest_paused => .{ .changed = .{
                    .snapshot = .{
                        .timer = snapshot.timer,
                        .current = null,
                    },
                    .task_effect = .{ .mark_done = target_id },
                } },
            };
        },

        .toggle => switch (state) {
            .idle, .focus_expired, .rest_expired => .no_op,
            .focus_running, .rest_running => .{ .changed = .{
                .snapshot = .{
                    .timer = pauseTimer(snapshot.timer, now_ms),
                    .current = snapshot.current,
                },
            } },
            .focus_paused, .rest_paused => .{ .changed = .{
                .snapshot = .{
                    .timer = resumeTimer(snapshot.timer, now_ms),
                    .current = snapshot.current,
                },
            } },
        },

        .start_focus => {
            if (snapshot.current == null) return .{ .refused = .no_current_task };

            return switch (state) {
                .idle, .focus_expired, .rest_running, .rest_paused, .rest_expired => .{
                    .changed = .{
                        .snapshot = .{
                            .timer = startTimer(.focus, durations, now_ms),
                            .current = snapshot.current,
                        },
                    },
                },
                .focus_running, .focus_paused => .no_op,
            };
        },

        .start_break => switch (state) {
            .idle, .focus_expired, .rest_expired => .{ .changed = .{
                .snapshot = .{
                    .timer = startTimer(.rest, durations, now_ms),
                    .current = snapshot.current,
                },
            } },
            .focus_running, .focus_paused => .{ .refused = .stop_focus_first },
            .rest_running, .rest_paused => .no_op,
        },

        .stop => switch (state) {
            .idle => .no_op,
            .focus_running,
            .focus_paused,
            .focus_expired,
            .rest_running,
            .rest_paused,
            .rest_expired,
            => .{ .changed = .{
                .snapshot = .{
                    .timer = .idle,
                    .current = snapshot.current,
                },
            } },
        },

        .delete_task => |target_id| {
            if (snapshot.current != target_id) {
                return .{ .changed = .{
                    .snapshot = snapshot,
                    .task_effect = .{ .delete = target_id },
                } };
            }

            return switch (state) {
                .idle, .focus_expired, .rest_expired => .{ .changed = .{
                    .snapshot = .{
                        .timer = .idle,
                        .current = null,
                    },
                    .task_effect = .{ .delete = target_id },
                } },
                .focus_running, .focus_paused => .{ .refused = .stop_focus_first },
                .rest_running, .rest_paused => .{ .changed = .{
                    .snapshot = .{
                        .timer = snapshot.timer,
                        .current = null,
                    },
                    .task_effect = .{ .delete = target_id },
                } },
            };
        },
    };
}

fn isFocusTimer(timer: Timer) bool {
    return switch (timer) {
        .idle => false,
        .running => |running| running.phase == .focus,
        .paused => |paused| paused.phase == .focus,
    };
}

fn startTimer(phase: Phase, durations: Durations, now_ms: i64) Timer {
    const interval_ms = durations.forPhase(phase);
    return .{ .running = .{
        .phase = phase,
        .deadline_ms = now_ms +| interval_ms,
        .interval_ms = interval_ms,
    } };
}

fn pauseTimer(timer: Timer, now_ms: i64) Timer {
    const running = timer.running;
    return .{ .paused = .{
        .phase = running.phase,
        .remaining_ms = timer_mod.remainingMs(timer, now_ms),
        .interval_ms = running.interval_ms,
    } };
}

fn resumeTimer(timer: Timer, now_ms: i64) Timer {
    const paused = timer.paused;
    return .{ .running = .{
        .phase = paused.phase,
        .deadline_ms = now_ms +| paused.remaining_ms,
        .interval_ms = paused.interval_ms,
    } };
}

test "transition table covers every cell in PROJECT.md" {
    const now_ms: i64 = 1_700_000_000_000;
    const durations = Durations.defaults;
    const task_a: TaskId = @fromBackingInt(@intCast(1));
    const task_b: TaskId = @fromBackingInt(@intCast(2));

    const active_remaining_ms: i64 = 10 * timer_mod.ms_per_minute;
    const rest_remaining_ms: i64 = 2 * timer_mod.ms_per_minute;

    const focus_running: Timer = .{ .running = .{
        .phase = .focus,
        .deadline_ms = now_ms + active_remaining_ms,
        .interval_ms = durations.focus_ms,
    } };
    const focus_paused: Timer = .{ .paused = .{
        .phase = .focus,
        .remaining_ms = active_remaining_ms,
        .interval_ms = durations.focus_ms,
    } };
    const focus_expired: Timer = .{ .running = .{
        .phase = .focus,
        .deadline_ms = now_ms,
        .interval_ms = durations.focus_ms,
    } };
    const rest_running: Timer = .{ .running = .{
        .phase = .rest,
        .deadline_ms = now_ms + rest_remaining_ms,
        .interval_ms = durations.rest_ms,
    } };
    const rest_paused: Timer = .{ .paused = .{
        .phase = .rest,
        .remaining_ms = rest_remaining_ms,
        .interval_ms = durations.rest_ms,
    } };
    const rest_expired: Timer = .{ .running = .{
        .phase = .rest,
        .deadline_ms = now_ms - 500,
        .interval_ms = durations.rest_ms,
    } };

    const fresh_focus: Timer = .{ .running = .{
        .phase = .focus,
        .deadline_ms = now_ms + durations.focus_ms,
        .interval_ms = durations.focus_ms,
    } };
    const fresh_rest: Timer = .{ .running = .{
        .phase = .rest,
        .deadline_ms = now_ms + durations.rest_ms,
        .interval_ms = durations.rest_ms,
    } };

    const Case = struct {
        label: []const u8,
        input_state: State,
        snapshot: Snapshot,
        action: Action,
        expected: Outcome,
    };

    const cases = [_]Case{
        // Idle row (7 actions)
        .{
            .label = "idle + switch_task",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_b } } },
        },
        .{
            .label = "idle + mark_done",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "idle + toggle",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .toggle,
            .expected = .no_op,
        },
        .{
            .label = "idle + start_focus",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .start_focus,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "idle + start_break",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .start_break,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_rest, .current = task_a },
            } },
        },
        .{
            .label = "idle + stop",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .stop,
            .expected = .no_op,
        },
        .{
            .label = "idle + delete_task",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .delete = task_a },
            } },
        },

        // FocusRunning row (7 actions)
        .{
            .label = "focus_running + switch_task",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .refused = .stop_focus_first },
        },
        .{
            .label = "focus_running + mark_done",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "focus_running + toggle",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .toggle,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_paused, .current = task_a },
            } },
        },
        .{
            .label = "focus_running + start_focus",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .start_focus,
            .expected = .no_op,
        },
        .{
            .label = "focus_running + start_break",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .start_break,
            .expected = .{ .refused = .stop_focus_first },
        },
        .{
            .label = "focus_running + stop",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .stop,
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "focus_running + delete_task",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .refused = .stop_focus_first },
        },

        // FocusPaused row (7 actions)
        .{
            .label = "focus_paused + switch_task",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .refused = .stop_focus_first },
        },
        .{
            .label = "focus_paused + mark_done",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "focus_paused + toggle",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .toggle,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_running, .current = task_a },
            } },
        },
        .{
            .label = "focus_paused + start_focus",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .start_focus,
            .expected = .no_op,
        },
        .{
            .label = "focus_paused + start_break",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .start_break,
            .expected = .{ .refused = .stop_focus_first },
        },
        .{
            .label = "focus_paused + stop",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .stop,
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "focus_paused + delete_task",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .refused = .stop_focus_first },
        },

        // FocusExpired row (7 actions)
        .{
            .label = "focus_expired + switch_task",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_b } } },
        },
        .{
            .label = "focus_expired + mark_done",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "focus_expired + toggle",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .toggle,
            .expected = .no_op,
        },
        .{
            .label = "focus_expired + start_focus",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .start_focus,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "focus_expired + start_break",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .start_break,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_rest, .current = task_a },
            } },
        },
        .{
            .label = "focus_expired + stop",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .stop,
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "focus_expired + delete_task",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .delete = task_a },
            } },
        },

        // BreakRunning row (7 actions)
        .{
            .label = "rest_running + switch_task",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_running, .current = task_b },
            } },
        },
        .{
            .label = "rest_running + mark_done",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_running, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "rest_running + toggle",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .toggle,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_paused, .current = task_a },
            } },
        },
        .{
            .label = "rest_running + start_focus",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .start_focus,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "rest_running + start_break",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .start_break,
            .expected = .no_op,
        },
        .{
            .label = "rest_running + stop",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .stop,
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "rest_running + delete_task",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_running, .current = null },
                .task_effect = .{ .delete = task_a },
            } },
        },

        // BreakPaused row (7 actions)
        .{
            .label = "rest_paused + switch_task",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_paused, .current = task_b },
            } },
        },
        .{
            .label = "rest_paused + mark_done",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_paused, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "rest_paused + toggle",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .toggle,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_running, .current = task_a },
            } },
        },
        .{
            .label = "rest_paused + start_focus",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .start_focus,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "rest_paused + start_break",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .start_break,
            .expected = .no_op,
        },
        .{
            .label = "rest_paused + stop",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .stop,
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "rest_paused + delete_task",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_paused, .current = null },
                .task_effect = .{ .delete = task_a },
            } },
        },

        // BreakExpired row (7 actions)
        .{
            .label = "rest_expired + switch_task",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .{ .switch_task = task_b },
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_b } } },
        },
        .{
            .label = "rest_expired + mark_done",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .{ .mark_done = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .mark_done = task_a },
            } },
        },
        .{
            .label = "rest_expired + toggle",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .toggle,
            .expected = .no_op,
        },
        .{
            .label = "rest_expired + start_focus",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .start_focus,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "rest_expired + start_break",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .start_break,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_rest, .current = task_a },
            } },
        },
        .{
            .label = "rest_expired + stop",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .stop,
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "rest_expired + delete_task",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .{ .delete_task = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .delete = task_a },
            } },
        },

        // Different-task actions never touch timer or Current
        .{
            .label = "focus_running + mark_done(other)",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .{ .mark_done = task_b },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_running, .current = task_a },
                .task_effect = .{ .mark_done = task_b },
            } },
        },
        .{
            .label = "focus_running + delete_task(other)",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .{ .delete_task = task_b },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_running, .current = task_a },
                .task_effect = .{ .delete = task_b },
            } },
        },
        .{
            .label = "focus_expired + mark_done(other)",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .{ .mark_done = task_b },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_expired, .current = task_a },
                .task_effect = .{ .mark_done = task_b },
            } },
        },
        .{
            .label = "idle(no current) + delete_task(other)",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = null },
            .action = .{ .delete_task = task_b },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = .idle, .current = null },
                .task_effect = .{ .delete = task_b },
            } },
        },

        // Switching to the task that is already Current is a no-op
        .{
            .label = "idle + switch_task(same)",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .{ .switch_task = task_a },
            .expected = .no_op,
        },
        .{
            .label = "focus_running + switch_task(same)",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .{ .switch_task = task_a },
            .expected = .no_op,
        },
        .{
            .label = "focus_expired + switch_task(same)",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .{ .switch_task = task_a },
            .expected = .no_op,
        },
        .{
            .label = "rest_running + switch_task(same)",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .{ .switch_task = task_a },
            .expected = .no_op,
        },

        // start_focus with no Current task is refused in every non-focus state
        .{
            .label = "idle(no current) + start_focus",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = null },
            .action = .start_focus,
            .expected = .{ .refused = .no_current_task },
        },
        .{
            .label = "rest_running(no current) + start_focus",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = null },
            .action = .start_focus,
            .expected = .{ .refused = .no_current_task },
        },
        .{
            .label = "rest_paused(no current) + start_focus",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = null },
            .action = .start_focus,
            .expected = .{ .refused = .no_current_task },
        },
        .{
            .label = "rest_expired(no current) + start_focus",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = null },
            .action = .start_focus,
            .expected = .{ .refused = .no_current_task },
        },

        // Space resolved in every state (with a Current task)
        .{
            .label = "idle + space",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "focus_running + space",
            .input_state = .focus_running,
            .snapshot = .{ .timer = focus_running, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_paused, .current = task_a },
            } },
        },
        .{
            .label = "focus_paused + space",
            .input_state = .focus_paused,
            .snapshot = .{ .timer = focus_paused, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = focus_running, .current = task_a },
            } },
        },
        .{
            .label = "focus_expired + space",
            .input_state = .focus_expired,
            .snapshot = .{ .timer = focus_expired, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "rest_running + space",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "rest_paused + space",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },
        .{
            .label = "rest_expired + space",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = task_a },
            .action = .space,
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = fresh_focus, .current = task_a },
            } },
        },

        // Space with no Current task is refused in every non-focus state
        .{
            .label = "idle(no current) + space",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = null },
            .action = .space,
            .expected = .{ .refused = .no_current_task },
        },
        .{
            .label = "rest_running(no current) + space",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = null },
            .action = .space,
            .expected = .{ .refused = .no_current_task },
        },
        .{
            .label = "rest_paused(no current) + space",
            .input_state = .rest_paused,
            .snapshot = .{ .timer = rest_paused, .current = null },
            .action = .space,
            .expected = .{ .refused = .no_current_task },
        },
        .{
            .label = "rest_expired(no current) + space",
            .input_state = .rest_expired,
            .snapshot = .{ .timer = rest_expired, .current = null },
            .action = .space,
            .expected = .{ .refused = .no_current_task },
        },

        // Selecting a first Current task when none is set
        .{
            .label = "idle(no current) + switch_task",
            .input_state = .idle,
            .snapshot = .{ .timer = .idle, .current = null },
            .action = .{ .switch_task = task_a },
            .expected = .{ .changed = .{ .snapshot = .{ .timer = .idle, .current = task_a } } },
        },
        .{
            .label = "rest_running(no current) + switch_task",
            .input_state = .rest_running,
            .snapshot = .{ .timer = rest_running, .current = null },
            .action = .{ .switch_task = task_a },
            .expected = .{ .changed = .{
                .snapshot = .{ .timer = rest_running, .current = task_a },
            } },
        },
    };

    for (cases) |case| {
        const actual_state = timer_mod.stateAt(case.snapshot.timer, now_ms);
        if (actual_state != case.input_state) {
            std.debug.print("case {s}: input state mismatch\n", .{case.label});
            return error.TestUnexpectedResult;
        }

        const actual = decide(case.snapshot, durations, case.action, now_ms);
        std.testing.expectEqualDeep(case.expected, actual) catch |err| {
            std.debug.print("case failed: {s}\n", .{case.label});
            return err;
        };
    }
}

test "pause then resume preserves remaining time to the millisecond" {
    const start_ms: i64 = 1_700_000_000_000;
    const durations = Durations.defaults;
    const task_a: TaskId = @fromBackingInt(@intCast(1));

    const started = decide(
        .{ .timer = .idle, .current = task_a },
        durations,
        .start_focus,
        start_ms,
    ).changed.snapshot;

    const pause_at_ms = start_ms + 321_654;
    const expected_remaining_ms = durations.focus_ms - 321_654;

    const paused = decide(started, durations, .toggle, pause_at_ms).changed.snapshot;
    try std.testing.expectEqual(
        expected_remaining_ms,
        timer_mod.remainingMs(paused.timer, pause_at_ms),
    );

    // Pausing across an hour of elapsed wall time keeps remaining_ms unchanged.
    const resume_at_ms = pause_at_ms + 60 * timer_mod.ms_per_minute;
    try std.testing.expectEqual(
        expected_remaining_ms,
        timer_mod.remainingMs(paused.timer, resume_at_ms),
    );

    const resumed = decide(paused, durations, .toggle, resume_at_ms).changed.snapshot;
    try std.testing.expectEqual(
        expected_remaining_ms,
        timer_mod.remainingMs(resumed.timer, resume_at_ms),
    );
    try std.testing.expectEqual(
        resume_at_ms + expected_remaining_ms,
        resumed.timer.running.deadline_ms,
    );
}

test "resolveSpace covers every timer state" {
    try std.testing.expectEqual(Action.start_focus, resolveSpace(.idle));
    try std.testing.expectEqual(Action.toggle, resolveSpace(.focus_running));
    try std.testing.expectEqual(Action.toggle, resolveSpace(.focus_paused));
    try std.testing.expectEqual(Action.start_focus, resolveSpace(.focus_expired));
    try std.testing.expectEqual(Action.start_focus, resolveSpace(.rest_running));
    try std.testing.expectEqual(Action.start_focus, resolveSpace(.rest_paused));
    try std.testing.expectEqual(Action.start_focus, resolveSpace(.rest_expired));
}

test "seeded model test preserves invariants across random actions and clock steps" {
    const task_pool = [_]TaskId{
        @fromBackingInt(@intCast(1)),
        @fromBackingInt(@intCast(2)),
        @fromBackingInt(@intCast(3)),
    };

    for (0..100) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();

        var snapshot: Snapshot = .{ .timer = .idle, .current = null };
        var durations = Durations.defaults;
        var now_ms: i64 = 1_700_000_000_000;

        for (0..500) |step| {
            const is_clock_step = rng.intRangeAtMost(u8, 0, 2) == 0;

            if (is_clock_step) {
                const was_paused = snapshot.timer == .paused;
                const paused_remaining_before = timer_mod.remainingMs(snapshot.timer, now_ms);

                // Mix small forward steps, large jumps past deadlines, and backwards NTP jumps.
                const delta_ms: i64 = switch (rng.intRangeAtMost(u8, 0, 3)) {
                    0 => rng.intRangeAtMost(i64, 1, 60_000),
                    1 => rng.intRangeAtMost(i64, 60_000, 30 * timer_mod.ms_per_minute),
                    2 => -rng.intRangeAtMost(i64, 1, 15 * timer_mod.ms_per_minute),
                    else => 0,
                };
                now_ms +|= delta_ms;

                if (was_paused) {
                    const remaining_after = timer_mod.remainingMs(snapshot.timer, now_ms);
                    if (remaining_after != paused_remaining_before) {
                        std.debug.print(
                            "model test failed: seed={d} step={d}: " ++
                                "paused remaining changed from {d} to {d}\n",
                            .{ seed, step, paused_remaining_before, remaining_after },
                        );
                        return error.TestUnexpectedResult;
                    }
                }
            } else {
                // Occasionally change duration preferences mid-session.
                if (rng.intRangeAtMost(u8, 0, 9) == 0) {
                    const focus_min = rng.intRangeAtMost(
                        u16,
                        timer_mod.min_duration_minutes,
                        timer_mod.max_duration_minutes,
                    );
                    const rest_min = rng.intRangeAtMost(
                        u16,
                        timer_mod.min_duration_minutes,
                        timer_mod.max_duration_minutes,
                    );
                    durations = try Durations.initMinutes(focus_min, rest_min);
                }

                const task_id = task_pool[rng.intRangeLessThan(usize, 0, task_pool.len)];
                const action: Action = switch (rng.intRangeAtMost(u8, 0, 7)) {
                    0 => .{ .switch_task = task_id },
                    1 => .{ .mark_done = task_id },
                    2 => .toggle,
                    3 => .space,
                    4 => .start_focus,
                    5 => .start_break,
                    6 => .stop,
                    else => .{ .delete_task = task_id },
                };

                const before = snapshot;
                const before_state = timer_mod.stateAt(before.timer, now_ms);
                const outcome = decide(snapshot, durations, action, now_ms);
                switch (outcome) {
                    .changed => |change| {
                        if (change.task_effect == null and std.meta.eql(before, change.snapshot)) {
                            std.debug.print(
                                "model test failed: seed={d} step={d}: " ++
                                    "changed outcome produced no state change or task effect\n",
                                .{ seed, step },
                            );
                            return error.TestUnexpectedResult;
                        }
                        snapshot = change.snapshot;
                    },
                    .no_op, .refused => {
                        if (!std.meta.eql(before, snapshot)) {
                            std.debug.print(
                                "model test failed: seed={d} step={d}: " ++
                                    "snapshot mutated on no-op or refusal\n",
                                .{ seed, step },
                            );
                            return error.TestUnexpectedResult;
                        }
                    },
                }

                // An active focus interval must keep the same Current task until it stops.
                const was_active_focus =
                    before_state == .focus_running or before_state == .focus_paused;
                const after_state = timer_mod.stateAt(snapshot.timer, now_ms);
                const still_active_focus =
                    after_state == .focus_running or after_state == .focus_paused;
                const current_changed = snapshot.current != before.current;
                if (was_active_focus and still_active_focus and current_changed) {
                    std.debug.print(
                        "model test failed: seed={d} step={d}: " ++
                            "current task changed during active focus interval\n",
                        .{ seed, step },
                    );
                    return error.TestUnexpectedResult;
                }
            }

            if (isFocusTimer(snapshot.timer) and snapshot.current == null) {
                std.debug.print(
                    "model test failed: seed={d} step={d}: focus timer without current task\n",
                    .{ seed, step },
                );
                return error.TestUnexpectedResult;
            }

            const remaining = timer_mod.remainingMs(snapshot.timer, now_ms);
            const upper_bound: i64 = switch (snapshot.timer) {
                .idle => 0,
                .running => |running| running.interval_ms,
                .paused => |paused| paused.interval_ms,
            };
            if (remaining < 0 or remaining > upper_bound) {
                std.debug.print(
                    "model test failed: seed={d} step={d}: remaining {d} outside [0, {d}]\n",
                    .{ seed, step, remaining, upper_bound },
                );
                return error.TestUnexpectedResult;
            }
        }
    }
}
