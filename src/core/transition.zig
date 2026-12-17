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
    delete_task: struct { id: TaskId, expected_title: []const u8 },

    pub fn targetTask(self: Action) ?TaskId {
        return switch (self) {
            .switch_task, .mark_done => |id| id,
            .delete_task => |target| target.id,
            .toggle, .space, .start_focus, .start_break, .stop => null,
        };
    }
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

        .delete_task => |target| {
            const target_id = target.id;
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

test "transition table covers every cell, space, other-task, and no-Current case" {
    const now: i64 = 1_700_000_000_000;
    const d = Durations.defaults;
    const a: TaskId = @fromBackingInt(1);
    const b: TaskId = @fromBackingInt(2);
    const f_rem = 10 * timer_mod.ms_per_minute;
    const r_rem = 2 * timer_mod.ms_per_minute;

    const H = struct {
        fn run(p: timer_mod.Phase, dl: i64, iv: i64) Timer {
            return .{ .running = .{ .phase = p, .deadline_ms = dl, .interval_ms = iv } };
        }
        fn pau(p: timer_mod.Phase, rm: i64, iv: i64) Timer {
            return .{ .paused = .{ .phase = p, .remaining_ms = rm, .interval_ms = iv } };
        }
        fn c(t: Timer, cur: ?TaskId) Outcome {
            return .{ .changed = .{ .snapshot = .{ .timer = t, .current = cur } } };
        }
        fn e(t: Timer, cur: ?TaskId, fx: TaskEffect) Outcome {
            return .{ .changed = .{
                .snapshot = .{ .timer = t, .current = cur },
                .task_effect = fx,
            } };
        }
        fn r(reason: Refusal) Outcome {
            return .{ .refused = reason };
        }
    };

    const id: Timer = .idle;
    const fr = H.run(.focus, now + f_rem, d.focus_ms);
    const fp = H.pau(.focus, f_rem, d.focus_ms);
    const fe = H.run(.focus, now, d.focus_ms);
    const rr = H.run(.rest, now + r_rem, d.rest_ms);
    const rp = H.pau(.rest, r_rem, d.rest_ms);
    const re = H.run(.rest, now - 500, d.rest_ms);
    const ff = H.run(.focus, now + d.focus_ms, d.focus_ms);
    const fb = H.run(.rest, now + d.rest_ms, d.rest_ms);

    const sw_b: Action = .{ .switch_task = b };
    const sw_a: Action = .{ .switch_task = a };
    const md_a: Action = .{ .mark_done = a };
    const dl_a: Action = .{ .delete_task = .{ .id = a, .expected_title = "Task" } };
    const done_a: TaskEffect = .{ .mark_done = a };
    const del_a: TaskEffect = .{ .delete = a };
    const done_b: TaskEffect = .{ .mark_done = b };
    const del_b: TaskEffect = .{ .delete = b };
    const stop_f = H.r(.stop_focus_first);
    const no_cur = H.r(.no_current_task);

    const Case = struct { State, Timer, ?TaskId, Action, Outcome };
    const cases = [_]Case{
        // Idle (8 actions)
        .{ .idle, id, a, sw_b, H.c(id, b) },
        .{ .idle, id, a, md_a, H.e(id, null, done_a) },
        .{ .idle, id, a, .toggle, .no_op },
        .{ .idle, id, a, .space, H.c(ff, a) },
        .{ .idle, id, a, .start_focus, H.c(ff, a) },
        .{ .idle, id, a, .start_break, H.c(fb, a) },
        .{ .idle, id, a, .stop, .no_op },
        .{ .idle, id, a, dl_a, H.e(id, null, del_a) },
        // FocusRunning (8 actions)
        .{ .focus_running, fr, a, sw_b, stop_f },
        .{ .focus_running, fr, a, md_a, H.e(id, null, done_a) },
        .{ .focus_running, fr, a, .toggle, H.c(fp, a) },
        .{ .focus_running, fr, a, .space, H.c(fp, a) },
        .{ .focus_running, fr, a, .start_focus, .no_op },
        .{ .focus_running, fr, a, .start_break, stop_f },
        .{ .focus_running, fr, a, .stop, H.c(id, a) },
        .{ .focus_running, fr, a, dl_a, stop_f },
        // FocusPaused (8 actions)
        .{ .focus_paused, fp, a, sw_b, stop_f },
        .{ .focus_paused, fp, a, md_a, H.e(id, null, done_a) },
        .{ .focus_paused, fp, a, .toggle, H.c(fr, a) },
        .{ .focus_paused, fp, a, .space, H.c(fr, a) },
        .{ .focus_paused, fp, a, .start_focus, .no_op },
        .{ .focus_paused, fp, a, .start_break, stop_f },
        .{ .focus_paused, fp, a, .stop, H.c(id, a) },
        .{ .focus_paused, fp, a, dl_a, stop_f },
        // FocusExpired (8 actions)
        .{ .focus_expired, fe, a, sw_b, H.c(id, b) },
        .{ .focus_expired, fe, a, md_a, H.e(id, null, done_a) },
        .{ .focus_expired, fe, a, .toggle, .no_op },
        .{ .focus_expired, fe, a, .space, H.c(ff, a) },
        .{ .focus_expired, fe, a, .start_focus, H.c(ff, a) },
        .{ .focus_expired, fe, a, .start_break, H.c(fb, a) },
        .{ .focus_expired, fe, a, .stop, H.c(id, a) },
        .{ .focus_expired, fe, a, dl_a, H.e(id, null, del_a) },
        // BreakRunning (8 actions)
        .{ .rest_running, rr, a, sw_b, H.c(rr, b) },
        .{ .rest_running, rr, a, md_a, H.e(rr, null, done_a) },
        .{ .rest_running, rr, a, .toggle, H.c(rp, a) },
        .{ .rest_running, rr, a, .space, H.c(ff, a) },
        .{ .rest_running, rr, a, .start_focus, H.c(ff, a) },
        .{ .rest_running, rr, a, .start_break, .no_op },
        .{ .rest_running, rr, a, .stop, H.c(id, a) },
        .{ .rest_running, rr, a, dl_a, H.e(rr, null, del_a) },
        // BreakPaused (8 actions)
        .{ .rest_paused, rp, a, sw_b, H.c(rp, b) },
        .{ .rest_paused, rp, a, md_a, H.e(rp, null, done_a) },
        .{ .rest_paused, rp, a, .toggle, H.c(rr, a) },
        .{ .rest_paused, rp, a, .space, H.c(ff, a) },
        .{ .rest_paused, rp, a, .start_focus, H.c(ff, a) },
        .{ .rest_paused, rp, a, .start_break, .no_op },
        .{ .rest_paused, rp, a, .stop, H.c(id, a) },
        .{ .rest_paused, rp, a, dl_a, H.e(rp, null, del_a) },
        // BreakExpired (8 actions)
        .{ .rest_expired, re, a, sw_b, H.c(id, b) },
        .{ .rest_expired, re, a, md_a, H.e(id, null, done_a) },
        .{ .rest_expired, re, a, .toggle, .no_op },
        .{ .rest_expired, re, a, .space, H.c(ff, a) },
        .{ .rest_expired, re, a, .start_focus, H.c(ff, a) },
        .{ .rest_expired, re, a, .start_break, H.c(fb, a) },
        .{ .rest_expired, re, a, .stop, H.c(id, a) },
        .{ .rest_expired, re, a, dl_a, H.e(id, null, del_a) },
        // Other-task actions never touch timer or Current
        .{ .focus_running, fr, a, .{ .mark_done = b }, H.e(fr, a, done_b) },
        .{ .focus_running, fr, a, .{ .delete_task = .{ .id = b, .expected_title = "Task" } }, H.e(fr, a, del_b) },
        .{ .idle, id, null, .{ .delete_task = .{ .id = b, .expected_title = "Task" } }, H.e(id, null, del_b) },
        // Switching to the already-Current task is a no-op
        .{ .idle, id, a, sw_a, .no_op },
        .{ .focus_running, fr, a, sw_a, .no_op },
        .{ .rest_running, rr, a, sw_a, .no_op },
        // No Current task: start_focus and space refused; switch_task selects Current
        .{ .idle, id, null, .start_focus, no_cur },
        .{ .rest_running, rr, null, .start_focus, no_cur },
        .{ .rest_paused, rp, null, .start_focus, no_cur },
        .{ .rest_expired, re, null, .start_focus, no_cur },
        .{ .idle, id, null, .space, no_cur },
        .{ .rest_running, rr, null, .space, no_cur },
        .{ .idle, id, null, sw_a, H.c(id, a) },
        .{ .rest_running, rr, null, sw_a, H.c(rr, a) },
    };

    for (cases) |c| {
        try std.testing.expectEqual(c[0], timer_mod.stateAt(c[1], now));
        try std.testing.expectEqualDeep(
            c[4],
            decide(.{ .timer = c[1], .current = c[2] }, d, c[3], now),
        );
    }

    // Pause then resume preserves remaining time to the millisecond across wall time.
    const started = decide(.{ .timer = id, .current = a }, d, .start_focus, now).changed.snapshot;
    const paused = decide(started, d, .toggle, now + 321_654).changed.snapshot;
    const resume_ms = now + 321_654 + 60 * timer_mod.ms_per_minute;
    const resumed = decide(paused, d, .toggle, resume_ms).changed.snapshot;
    try std.testing.expectEqual(
        resume_ms + d.focus_ms - 321_654,
        resumed.timer.running.deadline_ms,
    );
}

test "seeded model test preserves invariants across random actions and clock steps" {
    const pool = [_]TaskId{ @fromBackingInt(1), @fromBackingInt(2), @fromBackingInt(3) };

    for (0..20) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        var snap: Snapshot = .{ .timer = .idle, .current = null };
        var durations = Durations.defaults;
        var now: i64 = 1_700_000_000_000;

        for (0..200) |_| {
            if (rng.intRangeAtMost(u8, 0, 2) == 0) {
                const paused_before = timer_mod.remainingMs(snap.timer, now);
                const delta: i64 = switch (rng.intRangeAtMost(u8, 0, 3)) {
                    0 => rng.intRangeAtMost(i64, 1, 60_000),
                    1 => rng.intRangeAtMost(i64, 60_000, 30 * timer_mod.ms_per_minute),
                    2 => -rng.intRangeAtMost(i64, 1, 15 * timer_mod.ms_per_minute),
                    else => 0,
                };
                now +|= delta;
                if (snap.timer == .paused) {
                    const paused_after = timer_mod.remainingMs(snap.timer, now);
                    try std.testing.expectEqual(paused_before, paused_after);
                }
            } else {
                if (rng.intRangeAtMost(u8, 0, 9) == 0) {
                    durations = try Durations.initMinutes(
                        rng.intRangeAtMost(u16, 1, 180),
                        rng.intRangeAtMost(u16, 1, 180),
                    );
                }
                const tid = pool[rng.intRangeLessThan(usize, 0, pool.len)];
                const act: Action = switch (rng.intRangeAtMost(u8, 0, 7)) {
                    0 => .{ .switch_task = tid },
                    1 => .{ .mark_done = tid },
                    2 => .toggle,
                    3 => .space,
                    4 => .start_focus,
                    5 => .start_break,
                    6 => .stop,
                    else => .{ .delete_task = .{ .id = tid, .expected_title = "Task" } },
                };
                const before = snap;
                const b_st = timer_mod.stateAt(before.timer, now);
                switch (decide(snap, durations, act, now)) {
                    .changed => |ch| {
                        const eq = std.meta.eql(before, ch.snapshot);
                        try std.testing.expect(ch.task_effect != null or !eq);
                        snap = ch.snapshot;
                    },
                    .no_op, .refused => {},
                }
                const a_st = timer_mod.stateAt(snap.timer, now);
                const was_f = b_st == .focus_running or b_st == .focus_paused;
                const now_f = a_st == .focus_running or a_st == .focus_paused;
                try std.testing.expect(!(was_f and now_f and snap.current != before.current));
            }
            try std.testing.expect(!(isFocusTimer(snap.timer) and snap.current == null));
            const rem = timer_mod.remainingMs(snap.timer, now);
            const upper: i64 = switch (snap.timer) {
                .idle => 0,
                .running => |r| r.interval_ms,
                .paused => |p| p.interval_ms,
            };
            try std.testing.expect(rem >= 0 and rem <= upper);
        }
    }
}
