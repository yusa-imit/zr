//! Ends the tasks with zr when someone ends it: with Ctrl+C, with `kill`, or by closing the
//! terminal. By itself zr would end at once, and they would go on without it.
//!
//! Each task gets the signal and the time that it needs. Then zr ends by the same signal. Whoever
//! asks again does not want to wait, so the tasks are killed.

const std = @import("std");
const builtin = @import("builtin");
const process_tree = @import("../util/process_tree.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const SIG = posix.SIG;
const assert = @import("../stdx.zig").assert;
const posix = std.posix;

const is_windows = builtin.os.tag == .windows;
const signals = if (is_windows) [0]SIG{} else [_]SIG{ .HUP, .INT, .TERM };

/// `timeout` and others send a signal to zr and to its group. That is one question, not two.
const same_question: Io.Duration = .fromMilliseconds(500);

/// A process has one way to handle a signal, so there is one of these.
var state: struct {
    is_on: bool = false,
    io: Io = undefined,
    gpa: Allocator = undefined,
    /// What was to happen with the signals before.
    actions: [signals.len]?posix.Sigaction = undefined,
    /// From `handle`, which can do little else, to `listen`.
    pipe: [2]posix.fd_t = undefined,
    listener: std.Thread = undefined,
    /// The signal that came first, or 0.
    asked: std.atomic.Value(u8) = .init(0),
    /// `asked` is not 0 any more.
    came: Io.Event = .unset,
    /// For `running`.
    mutex: Io.Mutex = .init,
    running: std.DoublyLinkedList = .{},
} = .{};

/// A command that runs.
pub const Command = struct {
    id: std.process.Child.Id,
    node: std.DoublyLinkedList.Node = .{},
};

/// From here to `stop` zr does not leave its tasks behind. Where that fails, a signal ends only zr.
pub fn start(io: Io, gpa: Allocator) void {
    if (comptime is_windows) return;
    assert(!state.is_on); // zr has one run at a time.
    state.io = io;
    state.gpa = gpa;
    state.is_on = listenTo(&state.pipe);
    if (!state.is_on) return;
    for (signals, &state.actions) |signal, *action| {
        var before: posix.Sigaction = undefined;
        posix.sigaction(signal, null, &before);
        // `nohup` has zr ignore one.
        action.* = if (before.handler.handler == SIG.IGN) null else before;
        if (action.* == null) continue;
        const own: posix.Sigaction = .{
            .handler = .{ .handler = handle },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESTART,
        };
        posix.sigaction(signal, &own, null);
    }
}

fn listenTo(pipe: *[2]posix.fd_t) bool {
    if (std.c.pipe(pipe) != 0) return false;
    // No task may have them.
    for (pipe) |end| _ = std.c.fcntl(end, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC));
    state.listener = std.Thread.spawn(.{}, listen, .{}) catch {
        for (pipe) |end| _ = std.c.close(end);
        return false;
    };
    return true;
}

/// Ends zr if someone has asked for it. The tasks have ended.
pub fn stop() void {
    if (comptime is_windows) return;
    if (!state.is_on) return;
    for (signals, state.actions) |signal, action| {
        if (action) |before| posix.sigaction(signal, &before, null);
    }
    tell(0);
    state.listener.join();
    for (state.pipe) |end| _ = std.c.close(end);
    const asked = state.asked.load(.acquire);
    if (asked != 0) endBy(asked);
    state.is_on = false;
}

/// Whether nothing else may start, because someone ends zr.
pub fn isAsked() bool {
    return state.asked.load(.acquire) != 0;
}

/// Less than `duration` if someone ends zr meanwhile.
pub fn sleep(io: Io, duration: Io.Duration) void {
    state.came.waitTimeout(io, .{ .duration = .{ .raw = duration, .clock = .awake } }) catch {
        // It took all the time.
    };
}

/// Adds a command that has just started. `was_asked` is what `isAsked` said before its start: what
/// runs after a task then, to clean up, is not to end.
pub fn add(io: Io, gpa: Allocator, command: *Command, was_asked: bool) void {
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    state.running.append(&command.node);
    const signal = state.asked.load(.acquire);
    if (signal != 0 and !was_asked) send(io, gpa, command, signal);
}

pub fn remove(io: Io, command: *Command) void {
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    state.running.remove(&command.node);
}

/// Runs in the middle of anything, so it may do next to nothing.
fn handle(signal: SIG) callconv(.c) void {
    const number: u8 = @intCast(@backingInt(signal));
    _ = state.asked.cmpxchgStrong(0, number, .acq_rel, .acquire);
    const errno = std.c._errno().*;
    tell(number);
    std.c._errno().* = errno;
}

fn tell(number: u8) void {
    _ = std.c.write(state.pipe[1], &.{number}, 1);
}

fn listen() void {
    const io = state.io;
    var first: ?Io.Timestamp = null;
    // top-level loop: ends with the 0 from `stop`.
    while (true) {
        var number: [1]u8 = undefined;
        const count = posix.read(state.pipe[0], &number) catch return;
        if (count == 0 or number[0] == 0) return;
        const now: Io.Timestamp = .now(io, .awake);
        if (first) |time| {
            if (time.durationTo(now).nanoseconds < same_question.nanoseconds) continue;
            sendAll(@backingInt(SIG.KILL));
            endBy(state.asked.load(.acquire));
        }
        first = now;
        state.came.set(io);
        const is_from_terminal = number[0] == @backingInt(SIG.INT) and isInFront();
        if (!is_from_terminal) sendAll(number[0]);
    }
}

fn sendAll(signal: u8) void {
    state.mutex.lockUncancelable(state.io);
    defer state.mutex.unlock(state.io);
    var next = state.running.first;
    while (next) |node| : (next = node.next) {
        send(state.io, state.gpa, @fieldParentPtr("node", node), signal);
    }
}

fn send(io: Io, gpa: Allocator, command: *const Command, signal: u8) void {
    if (comptime is_windows) return;
    process_tree.send(io, gpa, command.id, @fromBackingInt(signal));
}

extern "c" fn getpgrp() posix.pid_t;
extern "c" fn tcgetpgrp(terminal: posix.fd_t) posix.pid_t;

/// Whether the terminal sends Ctrl+C to zr. Then it has sent it to the tasks too, and many programs
/// do not clean up if they get it twice.
fn isInFront() bool {
    const flags: posix.O = .{ .ACCMODE = .RDONLY, .NOCTTY = true, .CLOEXEC = true };
    const terminal = posix.openat(posix.AT.FDCWD, "/dev/tty", flags, 0) catch return false;
    defer _ = std.c.close(terminal);
    return tcgetpgrp(terminal) == getpgrp();
}

/// Who has started zr can see why it has ended. A shell ends the rest of a script too then.
fn endBy(signal: u8) noreturn {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(@fromBackingInt(signal), &action, null);
    posix.raise(@fromBackingInt(signal)) catch {};
    // The first process of a container does not end by a signal from itself.
    std.process.exit(128 + signal);
}
