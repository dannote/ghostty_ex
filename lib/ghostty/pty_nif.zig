const beam = @import("beam");
const root = @import("root");
const std = @import("std");
const builtin = @import("builtin");

const c = @import("c");

const PtyData = struct {
    master_fd: c_int,
    child_pid: c.pid_t,
    owner_pid: beam.pid,
    closed: std.atomic.Value(bool),
    thread: ?std.Thread,
};

pub const PtyResource = beam.Resource(PtyData, root, .{
    .Callbacks = PtyCallbacks,
});

pub const PtyCallbacks = struct {
    pub fn dtor(data: *PtyData) void {
        do_close(data);
    }
};

fn do_close(data: *PtyData) void {
    const closed_ptr = @constCast(&data.closed);
    if (closed_ptr.swap(true, .acq_rel)) return;
    _ = c.kill(data.child_pid, c.SIGHUP);
    _ = c.close(data.master_fd);

    if (data.thread) |thread| {
        thread.join();
        data.thread = null;
    }

    _ = c.waitpid(data.child_pid, null, c.WNOHANG);
}

fn get_errno() c_int {
    if (comptime builtin.os.tag == .macos)
        return c.__error().*
    else
        return c.__errno_location().*;
}

fn is_would_block(errno: c_int) bool {
    return errno == c.EAGAIN or errno == c.EWOULDBLOCK;
}

fn wait_for_fd(fd: c_int, events: c_short, timeout_ms: c_int) c_short {
    var pfd: c.struct_pollfd = .{
        .fd = fd,
        .events = events,
        .revents = 0,
    };

    while (true) {
        const rc = c.poll(&pfd, 1, timeout_ms);

        if (rc > 0) return pfd.revents;
        if (rc == 0) return 0;
        if (get_errno() == c.EINTR) continue;
        return 0;
    }
}

fn send_exit_status(status: c_int, closed: *std.atomic.Value(bool), owner: beam.pid) void {
    if (!closed.load(.acquire)) {
        const exit_status: i32 = if (c.WIFEXITED(status)) c.WEXITSTATUS(status) else 0;
        beam.send(owner, .{ .pty_exit, exit_status }, .{}) catch {};
    }
}

fn send_exit_and_wait(child_pid: c.pid_t, closed: *std.atomic.Value(bool), owner: beam.pid) void {
    var status: c_int = 0;

    var attempts: usize = 0;
    while (!closed.load(.acquire) and attempts < 100) : (attempts += 1) {
        const rc = c.waitpid(child_pid, &status, c.WNOHANG);
        if (rc == child_pid) {
            send_exit_status(status, closed, owner);
            return;
        }
        if (rc < 0) {
            send_exit_status(0, closed, owner);
            return;
        }
        _ = c.poll(null, 0, 1);
    }

    send_exit_status(0, closed, owner);
}

fn send_exit_if_child_exited(child_pid: c.pid_t, closed: *std.atomic.Value(bool), owner: beam.pid) bool {
    var status: c_int = 0;
    const rc = c.waitpid(child_pid, &status, c.WNOHANG);
    if (rc == child_pid) {
        send_exit_status(status, closed, owner);
        return true;
    }
    if (rc < 0) {
        send_exit_status(0, closed, owner);
        return true;
    }
    return false;
}

fn reader_loop(master_fd: c_int, child_pid: c.pid_t, owner: beam.pid, closed: *std.atomic.Value(bool)) void {
    var buf: [4096]u8 = undefined;

    beam.independent_context(.{});
    const env = beam.context.env;
    defer beam.free_env(env);
    beam.send(owner, .{.pty_ready}, .{}) catch {};
    beam.clear_env(env, .{});

    while (!closed.load(.acquire)) {
        const revents = wait_for_fd(master_fd, c.POLLIN | c.POLLHUP | c.POLLERR, 100);
        if (revents == 0) {
            if (send_exit_if_child_exited(child_pid, closed, owner)) return;
            continue;
        }

        if (revents & c.POLLIN != 0) {
            while (!closed.load(.acquire)) {
                const n = c.read(master_fd, &buf, buf.len);

                if (n > 0) {
                    beam.send(owner, .{ .pty_data, buf[0..@intCast(n)] }, .{}) catch {};
                    beam.clear_env(env, .{});
                    continue;
                }

                if (n < 0) {
                    const errno = get_errno();
                    if (errno == c.EINTR) continue;
                    if (is_would_block(errno)) break;
                    if (errno == c.EIO) {
                        send_exit_and_wait(child_pid, closed, owner);
                        return;
                    }
                    return;
                }

                // n == 0: EOF
                send_exit_and_wait(child_pid, closed, owner);
                return;
            }
        }

        if (revents & (c.POLLHUP | c.POLLERR) != 0 and revents & c.POLLIN == 0) {
            send_exit_and_wait(child_pid, closed, owner);
            return;
        }
    }
}

// Allocate before forkpty so the child can use only async-signal-safe calls until exec.
pub fn nif_pty_open(paths: []const []const u8, args: []const []const u8, cols: u16, rows: u16, owner: beam.pid, cwd: ?[]const u8, env: []const []const u8) !PtyResource {
    var ws: c.struct_winsize = .{
        .ws_col = cols,
        .ws_row = rows,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    if (args.len == 0) return error.missing_argv0;
    const candidates = try c_string_vector(allocator, paths);
    const argv = try c_string_vector(allocator, args);
    const envp = try c_string_vector(allocator, env);
    const cwd_z = if (cwd) |dir| try allocator.dupeSentinel(u8, dir, 0) else null;

    const shell_argv = try allocator.allocSentinel(?[*:0]u8, args.len + 1, null);
    shell_argv[0] = @constCast("/bin/sh");
    @memcpy(shell_argv[2..], argv[1..]);

    // SAFETY: initialized by forkpty below
    var master_fd: c_int = undefined;
    const pid = c.forkpty(&master_fd, null, null, &ws);
    if (pid < 0) return error.forkpty_failed;

    if (pid == 0) {
        if (cwd_z) |dir| {
            if (c.chdir(dir.ptr) != 0) c._exit(127);
        }
        exec_child(candidates, argv, envp, shell_argv);
        c._exit(127);
    }

    const flags = c.fcntl(master_fd, c.F_GETFL);
    _ = c.fcntl(master_fd, c.F_SETFL, flags | @as(c_int, c.O_NONBLOCK));

    var pending: PtyData = .{
        .master_fd = master_fd,
        .child_pid = pid,
        .owner_pid = owner,
        .closed = std.atomic.Value(bool).init(false),
        .thread = null,
    };
    const res = PtyResource.create(pending, .{}) catch |err| {
        do_close(&pending);
        return err;
    };
    errdefer res.release();

    const data = res.__payload;
    const closed_ptr = @constCast(&data.closed);
    const thread = std.Thread.spawn(.{}, reader_loop, .{ master_fd, pid, owner, closed_ptr }) catch
        return error.thread_spawn_failed;
    data.thread = thread;

    return res;
}

fn exec_child(candidates: []const ?[*:0]u8, argv: [:null]?[*:0]u8, envp: [:null]?[*:0]u8, shell_argv: [:null]?[*:0]u8) void {
    for (candidates) |path| {
        _ = c.execve(path, @ptrCast(argv.ptr), @ptrCast(envp.ptr));
        switch (get_errno()) {
            // execvp runs executable text without a shebang through the shell.
            c.ENOEXEC => {
                shell_argv[1] = path;
                _ = c.execve("/bin/sh", @ptrCast(shell_argv.ptr), @ptrCast(envp.ptr));
                return;
            },
            c.EACCES, c.ENOENT, c.ENOTDIR, c.ESTALE, c.ENODEV, c.ETIMEDOUT => continue,
            else => return,
        }
    }
}

fn c_string_vector(allocator: std.mem.Allocator, entries: []const []const u8) ![:null]?[*:0]u8 {
    const vector = try allocator.allocSentinel(?[*:0]u8, entries.len, null);
    for (entries, vector) |entry, *ptr| {
        ptr.* = (try allocator.dupeSentinel(u8, entry, 0)).ptr;
    }
    return vector;
}

pub fn nif_pty_write(res: PtyResource, data: []const u8) void {
    const pty = res.__payload;
    if (pty.closed.load(.acquire)) return;

    var off: usize = 0;
    while (off < data.len and !pty.closed.load(.acquire)) {
        const n = c.write(pty.master_fd, data.ptr + off, data.len - off);

        if (n > 0) {
            off += @intCast(n);
            continue;
        }

        if (n < 0) {
            const errno = get_errno();
            if (errno == c.EINTR) continue;

            if (is_would_block(errno)) {
                _ = wait_for_fd(pty.master_fd, c.POLLOUT, 100);
                continue;
            }
        }

        break;
    }
}

pub fn nif_pty_resize(res: PtyResource, cols: u16, rows: u16) void {
    const pty = res.__payload;
    if (pty.closed.load(.acquire)) return;

    var ws: c.struct_winsize = .{
        .ws_col = cols,
        .ws_row = rows,
        .ws_xpixel = 0,
        .ws_ypixel = 0,
    };
    _ = c.ioctl(pty.master_fd, c.TIOCSWINSZ, &ws);
    _ = c.kill(pty.child_pid, c.SIGWINCH);
}

pub fn nif_pty_os_pid(res: PtyResource) c.pid_t {
    return res.__payload.child_pid;
}

pub fn nif_pty_close(res: PtyResource) void {
    do_close(res.__payload);
}
