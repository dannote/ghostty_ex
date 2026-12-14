const beam = @import("beam");
const root = @import("root");
const std = @import("std");
const builtin = @import("builtin");

const c = @import("c");

const PtyData = struct {
    master_fd: c_int,
    status_fd: c_int,
    child_pid: c.pid_t,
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
    if (data.closed.swap(true, .acq_rel)) return;
    _ = c.shutdown(data.status_fd, c.SHUT_RDWR);
    if (data.thread) |thread| thread.join();
    _ = c.close(data.master_fd);
    _ = c.close(data.status_fd);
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

fn poll_fd(fd: c_int, events: c_short, timeout_ms: c_int) c_int {
    var pfd: c.struct_pollfd = .{
        .fd = fd,
        .events = events,
        .revents = 0,
    };

    while (true) {
        const ready = c.poll(&pfd, 1, timeout_ms);
        if (ready >= 0 or get_errno() != c.EINTR) return ready;
    }
}

fn send_data(owner: beam.pid, data: []const u8) void {
    beam.send(owner, .{ .pty_data, data }, .{}) catch {};
    beam.clear_env(beam.context.env, .{});
}

fn send_exit(owner: beam.pid, status: ?c_int) void {
    if (status) |value| {
        const code: i32 = if (c.WIFEXITED(value)) c.WEXITSTATUS(value) else 128 + c.WTERMSIG(value);
        beam.send(owner, .{ .pty_exit, code }, .{}) catch {};
    } else {
        beam.send(owner, .{ .pty_exit, .unknown }, .{}) catch {};
    }
}

const PtyRead = enum { data, pending, closed };

fn read_pty(fd: c_int, owner: beam.pid) PtyRead {
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = c.read(fd, &buf, buf.len);
        if (n == 0) return .closed;
        if (n > 0) {
            send_data(owner, buf[0..@intCast(n)]);
            return .data;
        }
        const errno = get_errno();
        if (errno == c.EINTR) continue;
        return if (is_would_block(errno)) .pending else .closed;
    }
}

fn reader_loop(data: *PtyData, owner: beam.pid) void {
    beam.independent_context(.{});
    defer beam.free_env(beam.context.env);

    var fds = [_]c.struct_pollfd{
        .{ .fd = data.master_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = data.status_fd, .events = c.POLLIN, .revents = 0 },
    };

    while (!data.closed.load(.acquire)) {
        const n = c.poll(&fds, fds.len, -1);
        if (data.closed.load(.acquire)) return;
        if (n < 0) {
            if (get_errno() == c.EINTR) continue;
            send_exit(owner, null);
            return;
        }

        if (fds[0].revents != 0 and read_pty(data.master_fd, owner) == .closed) fds[0].fd = -1;
        if (fds[1].revents == 0) continue;

        const status = read_monitor_value(data.status_fd);
        // Drain the final PTY output without waiting for descendants that still hold the slave.
        if (fds[0].fd >= 0) {
            for (0..64) |_| {
                if (data.closed.load(.acquire) or read_pty(data.master_fd, owner) != .data) break;
            }
        }
        if (!data.closed.load(.acquire)) send_exit(owner, status);
        return;
    }
}

const monitor_input_fd = c.STDIN_FILENO;
const monitor_status_fd = c.STDOUT_FILENO;

const LaunchFailure = enum(c_int) { monitor = 1, fork, terminal, chdir, exec, handshake };

const Command = struct {
    candidates: []const ?[*:0]u8,
    argv: [:null]?[*:0]u8,
    envp: [:null]?[*:0]u8,
    shell_argv: [:null]?[*:0]u8,
    cwd: ?[:0]u8,
};

pub fn nif_pty_open(paths: []const []const u8, args: []const []const u8, cols: u16, rows: u16, owner: beam.pid, cwd: ?[]const u8, env: []const []const u8, timeout_ms: ?u32) !PtyResource {
    const started = monotonic_now();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    if (args.len == 0) return error.missing_argv0;
    const argv = try c_string_vector(allocator, args);
    const shell_argv = try allocator.allocSentinel(?[*:0]u8, args.len + 1, null);
    shell_argv[0] = @constCast("/bin/sh");
    @memcpy(shell_argv[2..], argv[1..]);

    const command: Command = .{
        .candidates = try c_string_vector(allocator, paths),
        .argv = argv,
        .envp = try c_string_vector(allocator, env),
        .shell_argv = shell_argv,
        .cwd = if (cwd) |dir| try allocator.dupeSentinel(u8, dir, 0) else null,
    };
    const res = try launch_pty(command, cols, rows, started, timeout_ms);
    errdefer res.release();
    res.__payload.thread = std.Thread.spawn(.{}, reader_loop, .{ res.__payload, owner }) catch
        return error.thread_spawn_failed;
    return res;
}

fn launch_pty(command: Command, cols: u16, rows: u16, started: std.Io.Timestamp, timeout_ms: ?u32) !PtyResource {
    const master = c.posix_openpt(c.O_RDWR | c.O_NOCTTY | c.O_CLOEXEC | c.O_NONBLOCK);
    if (master < 0) return error.openpty_failed;
    errdefer _ = c.close(master);
    if (c.grantpt(master) != 0 or c.unlockpt(master) != 0) return error.openpty_failed;

    var slave_path: [c.PATH_MAX]u8 = undefined;
    const slave_name = if (c.ptsname_r(master, &slave_path, slave_path.len) == 0)
        @as(?[*:0]const u8, @ptrCast(&slave_path))
    else
        null;
    const winsize: c.struct_winsize = .{ .ws_col = cols, .ws_row = rows, .ws_xpixel = 0, .ws_ypixel = 0 };
    const socket_type = if (comptime builtin.os.tag == .linux) c.SOCK_STREAM | c.SOCK_CLOEXEC else c.SOCK_STREAM;
    var status: [2]c_int = undefined;
    if (c.socketpair(c.AF_UNIX, socket_type, 0, &status) != 0) return error.status_socket_failed;
    errdefer {
        _ = c.shutdown(status[0], c.SHUT_RDWR);
        _ = c.close(status[0]);
    }
    {
        defer _ = c.close(status[1]);

        if (comptime builtin.os.tag == .macos) {
            for (status) |fd| {
                if (c.fcntl(fd, c.F_SETFD, @as(c_int, c.FD_CLOEXEC)) < 0) return error.cloexec_failed;
            }
        }

        const fd_limit = c.getdtablesize();
        const monitor = c.fork();
        if (monitor < 0) return error.monitor_fork_failed;
        if (monitor == 0) monitor_child(command, master, slave_name, &winsize, status[1], fd_limit);
    }
    // The first monitor value is the child PID or a negated launch failure.
    const response = try read_launch_response(status[0], started, timeout_ms);
    if (response <= 0) return switch (response) {
        -@backingInt(LaunchFailure.monitor) => error.monitor_setup_failed,
        -@backingInt(LaunchFailure.fork) => error.child_fork_failed,
        -@backingInt(LaunchFailure.terminal) => error.controlling_terminal_failed,
        -@backingInt(LaunchFailure.chdir) => error.chdir_failed,
        -@backingInt(LaunchFailure.exec) => error.exec_failed,
        else => error.startup_read_failed,
    };

    return PtyResource.create(.{
        .master_fd = master,
        .status_fd = status[0],
        .child_pid = response,
        .closed = std.atomic.Value(bool).init(false),
        .thread = null,
    }, .{});
}

fn monotonic_now() std.Io.Timestamp {
    return std.Io.Clock.awake.now(beam.context.io);
}

fn read_launch_response(fd: c_int, started: std.Io.Timestamp, timeout_ms: ?u32) !c_int {
    var value: c_int = undefined;
    var bytes: []u8 = std.mem.asBytes(&value);
    var wait: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };

    while (bytes.len != 0) {
        const remaining: c_int = if (timeout_ms) |limit| wait: {
            const elapsed = started.durationTo(monotonic_now()).toMilliseconds();
            if (elapsed >= limit) return error.pty_start_timeout;
            break :wait @intCast(@min(limit - elapsed, std.math.maxInt(c_int)));
        } else -1;
        const ready = c.poll(&wait, 1, remaining);
        if (ready < 0 and get_errno() == c.EINTR) continue;
        if (ready == 0) continue;
        if (ready < 0) return error.startup_read_failed;

        const n = c.read(fd, bytes.ptr, bytes.len);
        if (n < 0 and get_errno() == c.EINTR) continue;
        if (n <= 0) return error.monitor_start_failed;
        bytes = bytes[@intCast(n)..];
    }
    return value;
}

fn launch_failed(fd: c_int, failure: LaunchFailure) noreturn {
    const value: u8 = @intCast(@backingInt(failure));
    while (c.write(fd, &value, 1) < 0 and get_errno() == c.EINTR) {}
    c._exit(127);
}

fn read_monitor_value(fd: c_int) ?c_int {
    var value: c_int = undefined;
    var bytes: []u8 = std.mem.asBytes(&value);
    while (bytes.len != 0) {
        const n = c.read(fd, bytes.ptr, bytes.len);
        if (n < 0 and get_errno() == c.EINTR) continue;
        if (n <= 0) return null;
        bytes = bytes[@intCast(n)..];
    }
    return value;
}

fn send_monitor_value(fd: c_int, value: c_int) void {
    var bytes: []const u8 = std.mem.asBytes(&value);
    while (bytes.len != 0) {
        const n = c.send(fd, bytes.ptr, bytes.len, c.MSG_NOSIGNAL);
        if (n < 0 and get_errno() == c.EINTR) continue;
        if (n <= 0) return;
        bytes = bytes[@intCast(n)..];
    }
}

fn close_extra_fds(fd_limit: c_int) void {
    if (comptime builtin.os.tag == .linux) {
        if (std.os.linux.syscall3(.close_range, 2, std.math.maxInt(c_uint), 0) == 0) return;
    }
    var fd: c_int = 2;
    while (fd < fd_limit) : (fd += 1) _ = c.close(fd);
}

// A separate parent restores SIGCHLD so it can reap the command.
// Use only async-signal-safe operations after forking the BEAM.
fn monitor_child(command: Command, master: c_int, slave_name: ?[*:0]const u8, winsize: *const c.struct_winsize, status_fd: c_int, fd_limit: c_int) noreturn {
    const slave = open_slave(master, slave_name);
    if (slave < 0 or c.ioctl(slave, c.TIOCSWINSZ, winsize) < 0) monitor_failed(status_fd, .terminal);
    const slave_copy = c.fcntl(slave, c.F_DUPFD, @as(c_int, 2));
    const status_copy = c.fcntl(status_fd, c.F_DUPFD, @as(c_int, 2));
    if (slave_copy < 0 or status_copy < 0) monitor_failed(status_fd, .monitor);

    if (c.dup2(slave_copy, monitor_input_fd) < 0 or c.dup2(status_copy, monitor_status_fd) < 0)
        monitor_failed(status_copy, .monitor);
    close_extra_fds(fd_limit);

    // A null handler is SIG_DFL on both supported platforms.
    var sigchld = std.mem.zeroes(c.struct_sigaction);
    if (c.setsid() < 0 or c.sigemptyset(&sigchld.sa_mask) != 0 or c.sigaction(c.SIGCHLD, &sigchld, null) != 0)
        monitor_failed(monitor_status_fd, .monitor);

    // A pipe created here cannot leak into a concurrent spawn from the BEAM.
    var startup: [2]c_int = undefined;
    if (c.pipe(&startup) != 0) monitor_failed(monitor_status_fd, .monitor);

    const pid = c.fork();
    if (pid < 0) monitor_failed(monitor_status_fd, .fork);
    if (pid == 0) {
        _ = c.close(startup[0]);
        start_child(command, startup[1]);
    }

    _ = c.close(monitor_input_fd);
    _ = c.close(startup[1]);
    await_child_exec(pid, startup[0]);
    _ = c.close(startup[0]);
    send_monitor_value(monitor_status_fd, pid);
    watch_child(pid);
    c._exit(0);
}

fn open_slave(master: c_int, slave_name: ?[*:0]const u8) c_int {
    const flags = c.O_RDWR | c.O_NOCTTY;
    if (comptime builtin.os.tag == .linux) {
        const peer = c.ioctl(master, c.TIOCGPTPEER, @as(c_int, flags));
        if (peer >= 0) return peer;
    }
    return if (slave_name) |name| c.open(name, flags) else -1;
}

fn monitor_failed(fd: c_int, stage: LaunchFailure) noreturn {
    send_monitor_value(fd, -@backingInt(stage));
    c._exit(127);
}

fn await_child_exec(pid: c.pid_t, startup_fd: c_int) void {
    var fds = [_]c.struct_pollfd{
        .{ .fd = monitor_status_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = startup_fd, .events = c.POLLIN, .revents = 0 },
    };
    while (true) {
        const ready = c.poll(&fds, fds.len, -1);
        if (ready < 0 and get_errno() == c.EINTR) continue;
        if (ready < 0 or fds[0].revents != 0) {
            terminate_child(pid);
            if (ready < 0) monitor_failed(monitor_status_fd, .handshake);
            c._exit(0);
        }

        var failure: u8 = undefined;
        const n = c.read(startup_fd, &failure, 1);
        if (n == 0) return; // The child's close-on-exec descriptor closed.
        if (n < 0 and get_errno() == c.EINTR) continue;
        if (n < 0) {
            terminate_child(pid);
            monitor_failed(monitor_status_fd, .handshake);
        }
        send_monitor_value(monitor_status_fd, -@as(c_int, failure));
        terminate_child(pid);
        c._exit(127);
    }
}

fn start_child(command: Command, startup_fd: c_int) noreturn {
    const startup = c.fcntl(startup_fd, c.F_DUPFD_CLOEXEC, @as(c_int, 3));
    if (startup < 0) launch_failed(startup_fd, .terminal);
    _ = c.close(startup_fd);
    if (c.setsid() < 0 or c.ioctl(monitor_input_fd, c.TIOCSCTTY, @as(c_int, 0)) < 0 or
        c.dup2(monitor_input_fd, c.STDOUT_FILENO) < 0 or c.dup2(monitor_input_fd, c.STDERR_FILENO) < 0) launch_failed(startup, .terminal);

    if (command.cwd) |dir| {
        if (c.chdir(dir.ptr) != 0) launch_failed(startup, .chdir);
    }

    for (command.candidates) |path| {
        _ = c.execve(path, @ptrCast(command.argv.ptr), @ptrCast(command.envp.ptr));
        switch (get_errno()) {
            // execvp runs executable text without a shebang through the shell.
            c.ENOEXEC => {
                command.shell_argv[1] = path;
                _ = c.execve("/bin/sh", @ptrCast(command.shell_argv.ptr), @ptrCast(command.envp.ptr));
                break;
            },
            c.EACCES, c.ENOENT, c.ENOTDIR, c.ESTALE, c.ENODEV, c.ETIMEDOUT => continue,
            else => break,
        }
    }
    launch_failed(startup, .exec);
}

const monitor_poll_ms = 25;
const hangup_grace_ms = 100;

fn watch_child(pid: c.pid_t) void {
    var status: c_int = undefined;
    while (true) {
        const result = wait_child(pid, &status, c.WNOHANG);
        if (result == pid) send_monitor_value(monitor_status_fd, status);
        if (result != 0) return;

        if (poll_fd(monitor_status_fd, c.POLLIN, monitor_poll_ms) != 0) {
            terminate_child(pid);
            return;
        }
    }
}

// The child PID stays reserved until the monitor reaps it.
fn terminate_child(pid: c.pid_t) void {
    _ = c.kill(pid, c.SIGHUP);
    for (0..hangup_grace_ms / monitor_poll_ms) |_| {
        _ = c.poll(null, 0, monitor_poll_ms);
        if (wait_child(pid, null, c.WNOHANG) != 0) return;
    }
    _ = c.kill(pid, c.SIGKILL);
    _ = wait_child(pid, null, 0);
}

fn wait_child(pid: c.pid_t, status: ?*c_int, options: c_int) c.pid_t {
    while (true) {
        const result = c.waitpid(pid, status, options);
        if (result >= 0 or get_errno() != c.EINTR) return result;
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
                if (poll_fd(pty.master_fd, c.POLLOUT, 100) < 0) break;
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
}

pub fn nif_pty_os_pid(res: PtyResource) c.pid_t {
    return res.__payload.child_pid;
}

pub fn nif_pty_close(res: PtyResource) void {
    do_close(res.__payload);
}
