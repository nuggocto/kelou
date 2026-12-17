//! Builds the main screen from a saved timer, task lists and the current time.

const std = @import("std");

const timer = @import("../../core/timer.zig");
const transition = @import("../../core/transition.zig");
const store = @import("../../storage/store.zig");

const formatting = @import("formatting.zig");
const navigation = @import("selection.zig");

pub const no_task_placeholder = "No current task. Press a to add one.";
pub const max_todo_items: usize = 200;
pub const max_done_today_items: usize = 100;
pub const max_notes_items: usize = 100;
pub const max_history_items: usize = 300;

pub const Progress = struct {
    elapsed_ms: i64,
    interval_ms: i64,
};

/// Plain screen model rendered by the TUI from a `store.Loaded` snapshot and lists.
pub const Model = struct {
    state: timer.State,
    progress: ?Progress,
    task_text: []const u8,
    has_task: bool,
    last_note_first_line: ?[]const u8,
    todo: []const store.TaskRow,
    done_today: []const store.TaskRow,
    selected: ?navigation.SelectedTask,
    focus_minutes: u16,
    rest_minutes: u16,
    interval_minutes: u16 = 0,
    deadline_ms: ?i64 = null,
    countdown_buf: [timer.max_formatted_len]u8 = undefined,
    countdown_len: usize = 0,
    status_buf: [32]u8 = undefined,
    status_len: usize = 0,
    durations_buf: [48]u8 = undefined,
    durations_len: usize = 0,

    pub fn countdownText(self: *const Model) ?[]const u8 {
        if (self.countdown_len == 0) return null;
        return self.countdown_buf[0..self.countdown_len];
    }

    pub fn statusText(self: *const Model) []const u8 {
        return self.status_buf[0..self.status_len];
    }

    pub fn durationsText(self: *const Model) []const u8 {
        return self.durations_buf[0..self.durations_len];
    }
};

pub const Inputs = struct {
    snapshot: transition.Snapshot,
    durations: timer.Durations,
    current_title: ?[]const u8 = null,
    latest_note: ?[]const u8 = null,
    todo: []const store.TaskRow = &.{},
    done_today: []const store.TaskRow = &.{},
    selection: *navigation.Selection,
    now_ms: i64,
};

/// Builds the plain view model for the main screen using `timer.stateAt` and
/// `timer.formatRemaining` so the TUI and Waybar always agree.
pub fn build(in: Inputs) Model {
    const state = timer.stateAt(in.snapshot.timer, in.now_ms);
    const remaining_ms = timer.remainingMs(in.snapshot.timer, in.now_ms);
    const progress: ?Progress = switch (state) {
        .focus_running, .rest_running => .{
            .elapsed_ms = in.snapshot.timer.running.interval_ms - remaining_ms,
            .interval_ms = in.snapshot.timer.running.interval_ms,
        },
        .focus_paused, .rest_paused => .{
            .elapsed_ms = in.snapshot.timer.paused.interval_ms - remaining_ms,
            .interval_ms = in.snapshot.timer.paused.interval_ms,
        },
        .idle, .focus_expired, .rest_expired => null,
    };

    const focus_min: u16 = @intCast(@divExact(in.durations.focus_ms, timer.ms_per_minute));
    const rest_min: u16 = @intCast(@divExact(in.durations.rest_ms, timer.ms_per_minute));
    const interval_min: u16 = switch (in.snapshot.timer) {
        .idle => 0,
        .running => |r| @intCast(@divExact(r.interval_ms, timer.ms_per_minute)),
        .paused => |p| @intCast(@divExact(p.interval_ms, timer.ms_per_minute)),
    };

    const deadline_ms: ?i64 = switch (state) {
        .focus_running, .rest_running => in.snapshot.timer.running.deadline_ms,
        .idle, .focus_paused, .rest_paused, .focus_expired, .rest_expired => null,
    };

    var model: Model = .{
        .state = state,
        .progress = progress,
        .task_text = in.current_title orelse no_task_placeholder,
        .has_task = in.current_title != null,
        .last_note_first_line = formatting.firstLine(in.latest_note),
        .todo = in.todo,
        .done_today = in.done_today,
        .selected = in.selection.resolve(in.snapshot.current, in.current_title, null, in.todo),
        .focus_minutes = focus_min,
        .rest_minutes = rest_min,
        .interval_minutes = interval_min,
        .deadline_ms = deadline_ms,
    };

    const countdown_slice: []const u8 = switch (state) {
        .idle => "",
        .focus_running, .focus_paused, .rest_running, .rest_paused => timer.formatRemaining(
            &model.countdown_buf,
            remaining_ms,
        ),
        .focus_expired, .rest_expired => timer.formatRemaining(&model.countdown_buf, 0),
    };
    model.countdown_len = countdown_slice.len;

    const status_slice = switch (state) {
        .idle => formatting.writeFixed(&model.status_buf, "Idle", .{}),
        .focus_running => formatting.writeFixed(&model.status_buf, "Focus  {s}", .{countdown_slice}),
        .focus_paused => formatting.writeFixed(&model.status_buf, "Paused  {s}", .{countdown_slice}),
        .focus_expired => formatting.writeFixed(&model.status_buf, "Time's up", .{}),
        .rest_running => formatting.writeFixed(&model.status_buf, "Break  {s}", .{countdown_slice}),
        .rest_paused => formatting.writeFixed(&model.status_buf, "Paused  Break  {s}", .{countdown_slice}),
        .rest_expired => formatting.writeFixed(&model.status_buf, "Break over", .{}),
    };
    model.status_len = status_slice.len;

    const durations_slice = formatting.writeFixed(
        &model.durations_buf,
        "Focus {d}m · Break {d}m",
        .{ focus_min, rest_min },
    );
    model.durations_len = durations_slice.len;

    return model;
}

test "build formats every timer state" {
    const now: i64 = 1_700_000_000_000;
    const tid: transition.TaskId = @fromBackingInt(1);
    const d = timer.Durations.defaults;
    const f_rem = 18 * timer.ms_per_minute + 42 * timer.ms_per_second;
    const r_rem = 4 * timer.ms_per_minute + 12 * timer.ms_per_second;
    var sel: navigation.Selection = .{};

    const empty = build(.{
        .snapshot = .{ .timer = .idle, .current = null },
        .durations = d,
        .selection = &sel,
        .now_ms = now,
    });
    try std.testing.expect(!empty.has_task);
    try std.testing.expectEqual(@as(?[]const u8, null), empty.last_note_first_line);
    try std.testing.expectEqualStrings(no_task_placeholder, empty.task_text);
    try std.testing.expectEqualStrings("Idle", empty.statusText());
    try std.testing.expectEqualStrings("Focus 25m · Break 5m", empty.durationsText());

    const H = struct {
        fn run(p: timer.Phase, dl: i64, iv: i64) timer.Timer {
            return .{ .running = .{ .phase = p, .deadline_ms = dl, .interval_ms = iv } };
        }
        fn pau(p: timer.Phase, rm: i64, iv: i64) timer.Timer {
            return .{ .paused = .{ .phase = p, .remaining_ms = rm, .interval_ms = iv } };
        }
    };
    const Case = struct { timer.Timer, ?transition.TaskId, ?[]const u8, []const u8 };
    const cases = [_]Case{
        .{ .idle, tid, "Nav", "Idle" },
        .{ H.run(.focus, now + f_rem, d.focus_ms), tid, "Nav", "Focus  18:42" },
        .{ H.pau(.focus, f_rem, d.focus_ms), tid, "Nav", "Paused  18:42" },
        .{ H.run(.focus, now, d.focus_ms), tid, "Nav", "Time's up" },
        .{ H.run(.rest, now + r_rem, d.rest_ms), null, null, "Break  04:12" },
        .{ H.pau(.rest, r_rem, d.rest_ms), null, null, "Paused  Break  04:12" },
        .{ H.run(.rest, now - 1, d.rest_ms), null, null, "Break over" },
    };
    for (cases) |c| {
        const snap: transition.Snapshot = .{ .timer = c[0], .current = c[1] };
        const m = build(.{
            .snapshot = snap,
            .durations = d,
            .current_title = c[2],
            .selection = &sel,
            .now_ms = now,
        });
        try std.testing.expectEqualStrings(c[3], m.statusText());
    }
}

test "model holds Current, Last note, Todo, Done today; selection tracks task id and clamps" {
    const now: i64 = 1_700_000_000_000;
    const d = timer.Durations.defaults;
    const id_cur: transition.TaskId = @fromBackingInt(1);
    const id_a: transition.TaskId = @fromBackingInt(2);
    const id_b: transition.TaskId = @fromBackingInt(3);
    const id_done: transition.TaskId = @fromBackingInt(4);

    var title_a = "Write import".*;
    var title_b = "Reply issue".*;
    var title_done = "Fix bug".*;
    const todo = [_]store.TaskRow{
        .{ .id = id_a, .title = &title_a, .created_at_ms = now, .completed_at_ms = null },
        .{ .id = id_b, .title = &title_b, .created_at_ms = now + 1, .completed_at_ms = null },
    };
    const done = [_]store.TaskRow{
        .{ .id = id_done, .title = &title_done, .created_at_ms = now, .completed_at_ms = now + 2 },
    };

    var sel: navigation.Selection = .{};
    const snap: transition.Snapshot = .{ .timer = .idle, .current = id_cur };
    const note = "Next: check Tab\nSecond line";
    const m0 = build(.{
        .snapshot = snap,
        .durations = d,
        .current_title = "Fix nav",
        .latest_note = note,
        .todo = &todo,
        .done_today = &done,
        .selection = &sel,
        .now_ms = now,
    });
    try std.testing.expectEqualStrings("Next: check Tab", m0.last_note_first_line.?);
    try std.testing.expectEqual(@as(usize, 2), m0.todo.len);
    try std.testing.expectEqual(@as(usize, 1), m0.done_today.len);
    try std.testing.expectEqual(id_cur, m0.selected.?.id);
    try std.testing.expect(m0.selected.?.is_current);

    // Move down to second Todo item, then remove it: selection clamps to remaining Todo item.
    sel.move(1, id_cur, "Fix nav", &todo);
    sel.move(1, id_cur, "Fix nav", &todo);
    const m1 = build(.{
        .snapshot = snap,
        .durations = d,
        .current_title = "Fix nav",
        .todo = &todo,
        .done_today = &done,
        .selection = &sel,
        .now_ms = now,
    });
    try std.testing.expectEqual(@as(?[]const u8, null), m1.last_note_first_line);
    try std.testing.expectEqual(id_b, m1.selected.?.id);
    try std.testing.expect(!m1.selected.?.is_current);

    const m2 = build(.{
        .snapshot = snap,
        .durations = d,
        .current_title = "Fix nav",
        .todo = todo[0..1],
        .done_today = &done,
        .selection = &sel,
        .now_ms = now,
    });
    try std.testing.expectEqual(id_a, m2.selected.?.id);
}
