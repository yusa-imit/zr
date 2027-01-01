//! Ends the tasks with zr when someone ends it: with Ctrl+C, with `kill`, or by closing the
//! terminal. By itself zr would end at once, and they would go on without it.
//!
//! Each task gets the signal and the time that it needs. Then zr ends by the same signal. Whoever
//! asks again does not want to wait, so the tasks are killed.
//!
//! `zr watch --restart` ends the tasks too, and goes on itself.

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

const signal_to_end: u8 = if (is_windows) 0 else @backingInt(SIG.TERM);
const signal_to_kill: u8 = if (is_windows) 0 else @backingInt(SIG.KILL);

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
    /// Whether the run is to end, but not zr.
    is_over: std.atomic.Value(bool) = .init(false),
    /// `isAsked` has become true.
    came: Io.Event = .unset,
    /// For all below.
    mutex: Io.Mutex = .init,
    /// How many runs there have been.
    runs_count: u32 = 0,
    is_running: bool = false,
    running: std.DoublyLinkedList = .{},
} = .{};

/// A command that runs.
pub const Command = struct {
    id: std.process.Child.Id,
    node: std.DoublyLinkedList.Node = .{},
};

/// From here to `stop` zr does not leave its tasks behind. Where that fails, a signal ends only zr.
pub fn start(io: Io, gpa: Allocator) void {
    setRunning(io, true);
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

fn setRunning(io: Io, is_running: bool) void {
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    assert(state.is_running != is_running); // zr has one run at a time.
    state.is_running = is_running;
    if (is_running) state.runs_count += 1;
    if (state.is_over.swap(false, .acq_rel)) state.came.reset();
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
pub fn stop(io: Io) void {
    setRunning(io, false);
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

/// Whether nothing else may start, because someone ends zr or the run.
pub fn isAsked() bool {
    return state.asked.load(.acquire) != 0 or isOver();
}

/// Whether someone has ended this run with `endRun`.
pub fn isOver() bool {
    return state.is_over.load(.acquire);
}

/// A run that someone has ended.
pub const Ended = struct {
    number: u32,
    /// All processes of its tasks. One that a task has started may end later than the task.
    family: std.ArrayList(process_tree.Id) = .empty,

    /// Whether none of them is there any more.
    pub fn isGone(self: *const Ended, io: Io) bool {
        for (self.family.items) |process| if (process_tree.isThere(io, process)) return false;
        return true;
    }

    /// Ends the tasks that still run, and what they have started.
    pub fn kill(self: *const Ended, io: Io, gpa: Allocator) void {
        for (self.family.items) |process| {
            if (process_tree.isThere(io, process)) process_tree.kill(io, gpa, process);
        }
        state.mutex.lockUncancelable(io);
        defer state.mutex.unlock(io);
        const is_same = state.is_running and state.runs_count == self.number;
        if (is_same) sendToEach(io, gpa, signal_to_kill);
    }
};

/// Lets each task of the run end, and no other one start. Null if there is no run now.
pub fn endRun(io: Io, arena: Allocator) ?Ended {
    state.mutex.lockUncancelable(io);
    defer state.mutex.unlock(io);
    if (!state.is_running) return null;
    state.is_over.store(true, .release);
    state.came.set(io);
    var ended: Ended = .{ .number = state.runs_count };
    var next = state.running.first;
    while (next) |node| : (next = node.next) {
        const command: *const Command = @fieldParentPtr("node", node);
        if (comptime is_windows) {
            process_tree.kill(io, arena, command.id);
        } else process_tree.sendTo(io, arena, &ended.family, command.id, .TERM);
    }
    return ended;
}

/// Less than `duration` if someone ends zr or the run meanwhile.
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
    if (was_asked or !isAsked()) return;
    const asked = state.asked.load(.acquire);
    send(io, gpa, command, if (asked != 0) asked else signal_to_end);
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
            sendAll(signal_to_kill);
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
    sendToEach(state.io, state.gpa, signal);
}

/// The caller has the mutex.
fn sendToEach(io: Io, gpa: Allocator, signal: u8) void {
    var next = state.running.first;
    while (next) |node| : (next = node.next) {
        send(io, gpa, @fieldParentPtr("node", node), signal);
    }
}

fn send(io: Io, gpa: Allocator, command: *const Command, signal: u8) void {
    // Windows has no signals.
    if (comptime is_windows) return process_tree.kill(io, gpa, command.id);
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
