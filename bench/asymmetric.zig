//! One producer thread, one consumer thread.

const builtin = @import("builtin");
const std = @import("std");
const vroom = @import("vroom");
const mimalloc = @import("mimalloc.zig");
const Allocator = std.mem.Allocator;
const ThreadSafeQueue = @import("ThreadSafeQueue.zig").ThreadSafeQueue;

var debug_allocator: std.heap.DebugAllocator(.{
    .safety = false,
    .stack_trace_frames = 0,
}) = .init;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    const Which = enum { debug, smp, c, vroom, mimalloc };
    const which = std.meta.stringToEnum(Which, args[1]) orelse @panic("bad allocator choice");
    const gpa = switch (which) {
        .debug => debug_allocator.allocator(),
        .smp => std.heap.smp_allocator,
        .c => if (builtin.link_libc) std.heap.c_allocator else @panic("need link libc"),
        .vroom => vroom.GeneralPurposeAllocator.allocator,
        .mimalloc => mimalloc.allocator,
    };

    queue.state = .run;

    const producer = try std.Thread.spawn(.{}, producerRun, .{ init.io, gpa });
    defer producer.join();

    const consumer = try std.Thread.spawn(.{}, consumerRun, .{ init.io, gpa });
    defer consumer.join();
}

var queue: ThreadSafeQueue([]const u8) = .empty;
var event: std.Io.Event = .unset;

fn producerRun(io: std.Io, gpa: Allocator) void {
    producerRunFallible(io, gpa) catch @panic("OOM");
}

fn producerRunFallible(io: std.Io, gpa: Allocator) !void {
    for (0..10000000) |n| {
        const string = try std.fmt.allocPrint(gpa, "{d}*{d} = {d}", .{ n, n, n * n });
        if (try queue.enqueue(io, gpa, &.{string})) event.set(io);
    }
    if (try queue.enqueue(io, gpa, &.{"end"})) event.set(io);
}

fn consumerRun(io: std.Io, gpa: Allocator) void {
    var sum: usize = 0;
    outer: while (true) {
        event.reset();
        while (queue.check(io)) |strings| {
            for (strings) |string| {
                if (std.mem.eql(u8, string, "end")) break :outer;
                defer gpa.free(string);
                for (string) |byte| sum += byte;
            }
        }
        event.waitUncancelable(io);
    }
    if (sum != 16002606398) @panic("wrong answer");
}
