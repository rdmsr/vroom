//! Thread pool with all threads doing roughly the same thing.

const builtin = @import("builtin");
const std = @import("std");
const vroom = @import("vroom");
const mimalloc = @import("mimalloc.zig");
const Allocator = std.mem.Allocator;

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

    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();

    for (0..20) |_| {
        var group: std.Io.Group = .init;
        defer group.await(io) catch {};

        for (0..2000) |i| {
            group.async(io, run, .{ gpa, i });
        }
    }
}

fn run(gpa: Allocator, n: usize) void {
    runFallible(gpa, n) catch @panic("OOM");
}

fn runFallible(gpa: Allocator, n: usize) !void {
    var numbers: std.ArrayList(usize) = .empty;
    defer numbers.deinit(gpa);

    for (0..n) |i| {
        try numbers.append(gpa, i);
    }

    var strings: std.AutoArrayHashMapUnmanaged(usize, []const u8) = .empty;
    defer {
        for (strings.values()) |v| gpa.free(v);
        strings.deinit(gpa);
    }

    for (numbers.items) |i| {
        try strings.put(gpa, n, try std.fmt.allocPrint(gpa, "{d}", .{i}));
    }
}
