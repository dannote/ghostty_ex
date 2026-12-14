const std = @import("std");
const g = @import("ghostty_vt");

fn fuzz_one(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var terminal: g.GhosttyTerminal = undefined;
    try std.testing.expect(g.ghostty_terminal_new(null, &terminal, 80, 24) == g.GHOSTTY_SUCCESS);
    defer g.ghostty_terminal_free(terminal);

    const max_scrollback: usize = 100;
    try std.testing.expect(g.ghostty_terminal_set(terminal, g.GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &max_scrollback) == g.GHOSTTY_SUCCESS);

    g.ghostty_terminal_vt_write(terminal, input.ptr, input.len);

    var state: g.GhosttyRenderState = undefined;
    if (g.ghostty_render_state_new(null, &state) == g.GHOSTTY_SUCCESS) {
        _ = g.ghostty_render_state_update(state, terminal);
        g.ghostty_render_state_free(state);
    }

    _ = g.ghostty_terminal_resize(terminal, 40, 12, 0, 0);

    g.ghostty_terminal_reset(terminal);
}

test "fuzz vt parser" {
    try std.testing.fuzz({}, fuzz_one, .{});
}
