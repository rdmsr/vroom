const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

extern "c" fn mi_malloc(size: usize) ?*anyopaque;
extern "c" fn mi_malloc_aligned(size: usize, alignment: usize) ?*anyopaque;
extern "c" fn mi_realloc(p: *anyopaque, newsize: usize) ?*anyopaque;
extern "c" fn mi_realloc_aligned(p: *anyopaque, newsize: usize, alignment: usize) ?*anyopaque;
extern "c" fn mi_usable_size(p: *const anyopaque) usize;
extern "c" fn mi_good_size(size: usize) usize;
extern "c" fn mi_free_sized(p: *anyopaque, size: usize) void;
extern "c" fn mi_free_sized_aligned(p: *anyopaque, size: usize, alignment: usize) void;

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    },
};

fn alloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    const a = alignment.toByteUnits();
    const ptr = if (a <= @sizeOf(usize))
        mi_malloc(len)
    else
        mi_malloc_aligned(len, a);
    return @ptrCast(ptr);
}

fn resize(_: *anyopaque, memory: []u8, _: Alignment, new_len: usize, _: usize) bool {
    return mi_good_size(new_len) == mi_usable_size(memory.ptr);
}

fn remap(_: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, _: usize) ?[*]u8 {
    if (mi_good_size(new_len) == mi_usable_size(memory.ptr)) return memory.ptr;
    const a = alignment.toByteUnits();
    const ptr = if (a <= @sizeOf(usize))
        mi_realloc(memory.ptr, new_len)
    else
        mi_realloc_aligned(memory.ptr, new_len, a);
    return @ptrCast(ptr);
}

fn free(_: *anyopaque, memory: []u8, alignment: Alignment, _: usize) void {
    const a = alignment.toByteUnits();
    if (a <= @sizeOf(usize)) {
        mi_free_sized(memory.ptr, memory.len);
    } else {
        mi_free_sized_aligned(memory.ptr, memory.len, a);
    }
}
