//! Draws title and settings inputs, leaving the cursor in the active field.

const vaxis = @import("vaxis");

const drawing = @import("text.zig");

const AppState = @import("../app.zig").AppState;
const SettingsField = @import("../settings.zig").Field;
const Renderer = @import("renderer.zig").Renderer;

pub fn drawModalAt(
    win: vaxis.Window,
    renderer: *Renderer,
    app: *AppState,
    row: u16,
    label_col: u16,
    value_col: u16,
    right_col: u16,
) void {
    switch (app.mode) {
        .main, .confirm_delete, .notes, .confirm_delete_note, .history => {},
        .new_task, .edit_title => {
            const prompt = if (app.mode == .new_task) "New task" else "Edit title";
            drawing.printAt(win, row, label_col, prompt, .{ .bold = true });

            const input_width = right_col -| value_col;
            if (input_width > 0) {
                const input_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row,
                    .width = input_width,
                    .height = 1,
                });
                app.title_input.draw(input_win);
            }
        },
        .edit_settings => {
            const fields = [_]struct { field: SettingsField, label: []const u8 }{
                .{ .field = .focus, .label = "Focus (min)" },
                .{ .field = .rest, .label = "Break (min)" },
                .{ .field = .seasons, .label = "Seasons" },
            };
            for (fields, 0..) |f, idx| {
                const y = row + @as(u16, @intCast(idx));
                const sel = app.settings.field == f.field;
                if (sel) drawing.printAt(win, y, label_col, "▌", renderer.palette.selectedStyle());
                drawing.printAt(
                    win,
                    y,
                    label_col + 2,
                    f.label,
                    if (sel) renderer.palette.selectedStyle() else .{ .dim = true },
                );
            }

            const avail_width = right_col -| value_col;
            const field_width: u16 = @min(avail_width, 12);
            if (field_width > 0) {
                const focus_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row,
                    .width = field_width,
                    .height = 1,
                });
                const rest_win = win.child(.{
                    .x_off = value_col,
                    .y_off = row + 1,
                    .width = field_width,
                    .height = 1,
                });
                // Draw the active text field last so libvaxis places the cursor in it.
                if (app.settings.field == .focus) {
                    app.settings.rest_input.draw(rest_win);
                    app.settings.focus_input.draw(focus_win);
                } else {
                    app.settings.focus_input.draw(focus_win);
                    app.settings.rest_input.draw(rest_win);
                }
                if (app.settings.field == .seasons) win.hideCursor();
            }

            const season_label = if (app.settings.southern) "‹ Southern ›" else "‹ Northern ›";
            drawing.printClipped(
                win,
                row + 2,
                value_col,
                avail_width,
                season_label,
                if (app.settings.field == .seasons) .{ .bold = true } else .{},
            );
        },
    }
}
