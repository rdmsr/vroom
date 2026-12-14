//! Vroom - a fast general-purpose memory allocator for Zig.
//!
//! Design overview
//! ---------------
//! This design is mostly inspired by Microsoft's mimalloc [1], with a few
//! tweaks of my own. A lot of mimalloc's ideas come from Jeff Bonwick's seminal
//! papers[2][3] on the slab allocator from the Solaris operating system.
//!
//! Memory is allocated in 4 MiB "chunks" which are itself split into 64-kib
//! slices, which are combined to form slabs. Small slabs take up only one such
//! slice, while medium slabs take 8, and large slabs take the whole chunk. The
//! size of the slab depends on the size of the objects being allocated from it,
//! and slabs are then carved into fixed-size objects used to fulfill allocation
//! requests.
//!
//! All chunks and slabs are kept track of in a per-thread heap.
//!
//! Slabs are kept track of in 'bins' where each bin maps to a particular size,
//! these sizes are selected from 'linear-log' scheme[4] from (notably) jemalloc,
//! which helps cap fragmentation.
//!
//! Chunk and Slab metadata is stored inline at the beginning of a chunk,
//! and can be retrieved cheaply by simply aligning an address to its 4 MiB
//! boundary to retrieve the chunk, then index the slab from that.
//!
//! A lot of effort goes into avoiding blowing up the allocator's RSS, notably
//! unused slabs are returned to the OS (physically) using madvise if they sit
//! unused for a given period (10ms), otherwise they will be reused if needed.
//!
//! Multi-threading
//! ---------------
//! Vroom is specifically designed to handle asymmetric and multi-threaded
//! workloads well without sacrificing performance. This is achieved by using
//! /free-list sharding/, where each slab has a lock-free MPSC
//! (multi-producer, single-consumer) list of remote frees, where frees from
//! remote threads are all stored.
//!
//! However, things get a bit more complicated when we take full slabs into
//! account. As an optimization, full slabs (i.e slabs where all objects are
//! allocated) are moved in a special "full slabs" bin; when a remote free
//! occurs on that slab, we would like to move that slab back to its proper bin
//! (which contains other partial slabs), but this is not feasible remotely
//! without taking a lock, which we would like to avoid.
//!
//! The way this is fixed is to have a per-heap /delayed free/ list: state bits
//! are stored in the low bits of the slab's remote free list, and when a slab
//! becomes full, its remote free list's state is marked to 'delayed'. When
//! a remote freer notices that the list is marked 'delayed', it pushes to heap's
//! delayed free list and exchanges the state back to 'normal' (N.B: there is
//! also a 'delaying' pseudo-state to protect against heap teardown).
//!
//! Once in a while, on allocation, a "garbage collection" slow path is
//! triggered that consumes the delayed free list and moves the slabs back to
//! their respective bin. This is done by making allocation pop from `free`, but
//! making local frees go into a `local_free` list, which is only appended to
//! `free` in the slow path, providing a natural "heartbeat" to call into the
//! slow path.
//!
//! The remote free list is collected in the following places:
//! * When a full slab is partial again (the path outlined above);
//! * When memory is needed (a slab needs to be refilled);
//! * In the slow path, periodically (the bins are walked in a round-robin manner
//!   once in a while)
//!
//! Most of these slow path operations, even though slow, are kept mostly O(1)
//! as to avoid huge periodic spikes.
//!
//! Abandonment
//! -----------
//! When a thread exits, it may have live memory it owns in other heaps. To
//! handle that remaining memory, the chunk is /abandoned/ and put on a global
//! list of abandoned chunks. When a chunk needs to get allocated by another
//! thread, it will first try to /adopt/ an abandoned chunk, and will transition
//! all the slabs to itself.
//!
//! Usage
//! -----
//! Vroom can be used in two main ways:
//!
//! 1. Through a per-thread `Heap` instance:
//!
//! ```
//! thread_local var my_heap: vroom.GeneralPurposeAllocator.Heap
//! ...
//! const allocator = my_heap.allocator();
//! defer my_heap.deinit();
//! ```
//! This is the recommended method, as the life-time of the allocator is
//! explicit and various methods can be chosen to store per-thread data (doesn't
//! have to be on TLS).
//!
//! 2. By using `allocator` directly:
//!
//! ```
//! const allocator = vroom.GeneralPurposeAllocator.allocator;
//! defer vroom.unregister();
//! ```
//!
//! When using this API, vroom will basically do like in (1), and manage a TLS
//! `Heap` instance for you. This is mostly intended for generic APIs that have
//! no knowledge of per-thread lifetime, e.g in thread pools. However, no effort
//! is being made to clean up memory used by threads automatically (and no such
//! mechanism exists in zig at the moment), which is why `unregister` must be
//! called explicitly by the thread on exit (this may prove cumbersome for some
//! APIs however unfortunately)
//!
//!
//! References
//! ----------
//! 1. Mimalloc: Free List Sharding in Action (Leijen, 2019)
//! 2. The Slab Allocator: An object caching kernel memory allocator (Bonwick, 1994)
//! 3. Magazines and Vmem: Extending the Slab allocator to many CPUs and arbitrary resources (Bonwick, 2001)
//! 4. https://pvk.ca/Blog/2015/06/27/linear-log-bucketing-fast-versatile-simple/

const std = @import("std");
const builtin = @import("builtin");

const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const assert = std.debug.assert;

/// Delay in milliseconds before free slices in a live chunk are purged
/// back to the OS.
const purge_delay_ms: i64 = 10;

fn now_ms() i64 {
    switch (builtin.os.tag) {
        .linux => {
            var ts: std.os.linux.timespec = undefined;
            _ = std.os.linux.clock_gettime(.MONOTONIC_COARSE, &ts);
            return @as(i64, ts.sec) * 1000 + @divTrunc(
                @as(i64, ts.nsec),
                1_000_000,
            );
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            var ts: std.c.timespec = undefined;
            _ = std.c.clock_gettime(.UPTIME_RAW, &ts);
            return @as(i64, ts.sec) * 1000 + @divTrunc(
                @as(i64, ts.nsec),
                1_000_000,
            );
        },
        .windows => return @intCast(std.os.windows.kernel32.GetTickCount64()),
        else => @compileError("port me!"),
    }
}

/// Decommits a range of addresses.
fn os_purge(addr: usize, len: usize) void {
    if (len == 0) return;
    switch (builtin.os.tag) {
        .linux => {
            const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(addr);
            std.posix.madvise(ptr, len, std.posix.MADV.DONTNEED) catch {};
        },
        .macos, .ios, .tvos, .watchos, .visionos => {
            const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(addr);
            std.posix.madvise(ptr, len, std.posix.MADV.FREE) catch {};
        },
        .windows => {
            _ = std.os.windows.VirtualAlloc(
                @ptrFromInt(addr),
                len,
                std.os.windows.MEM_RESET,
                std.os.windows.PAGE_READWRITE,
            ) catch {};
        },
        else => @compileError("Port me!"),
    }
}

/// Minimum block size in bytes.
const min_block_size = 8;
const direct_shift = std.math.log2_int(usize, min_block_size);

/// Chunks are 4 MiB regions requested from the OS and divided into 64 slices
/// of 64 KiB.
const chunk_size: usize = 4 * 1024 * 1024;
const slice_size: usize = 64 * 1024;
const slice_shift = std.math.log2_int(usize, slice_size);
const slices_per_chunk = chunk_size / slice_size;
const SliceIdx = std.math.Log2Int(u64);
const all_slices_mask: u64 = std.math.maxInt(u64);

/// Small slabs take 1 slice (64 KiB) for blocks up to 8 KiB.
/// Medium slabs take 8 slices (512 KiB) for blocks up to 64 KiB.
/// Large slabs take 64 slices (4 MiB) for blocks up to 512 KiB.
const small_slab_size_max = 8 * 1024;
const medium_slab_slices = 8;
const medium_slab_size_max = 64 * 1024;

/// Allocations up to 1024 bytes use a direct lookup table (`Heap.slabs_direct`)
/// on the fast path.
const direct_slab_max = 1024;
const direct_slab_count = (direct_slab_max >> direct_shift) + 1;

/// Allocations larger than 512 KiB are forwarded directly to the OS.
const large_size_max = 512 * 1024;

/// Maximum alignment served from the heap. Larger alignments go to the OS.
const align_max = 128;

const natural_align_max = 16;

comptime {
    assert(slices_per_chunk == 64);
    assert(slices_per_chunk % medium_slab_slices == 0);
    assert(std.math.isPowerOfTwo(chunk_size));
    assert(std.math.isPowerOfTwo(slice_size));
    assert(std.math.isPowerOfTwo(align_max));
    assert(align_max >= natural_align_max);
    assert(@sizeOf(Block) <= min_block_size);
    assert(bucket_to_size(size_to_bucket(small_slab_size_max)) ==
        small_slab_size_max);

    assert(bucket_to_size(size_to_bucket(medium_slab_size_max)) ==
        medium_slab_size_max);
}

/// Convert a bucket index to its corresponding block size in bytes.
fn bucket_to_size(index: usize) usize {
    if (index == 0) return 8;

    const i = index - 1;
    const group = i / 4;
    const offset = i % 4;

    if (group == 0) {
        return (offset + 1) * 16;
    }

    const shift: std.math.Log2Int(usize) = @intCast(group + 3);
    return (offset + 5) << shift;
}

/// Convert a size in bytes to its containing bucket index.
fn size_to_bucket(size: usize) usize {
    assert(size <= large_size_max);
    if (size <= 8) return 0;
    if (size <= 64) return ((size - 1) / 16) + 1;

    const lg = std.math.log2_int(usize, size - 1);
    const group: usize = lg - 5;
    const offset = ((size - 1) >> (lg - 2)) - 4;
    return 1 + (group * 4) + offset;
}

fn generate_generic_sizes(comptime n: usize) [n]usize {
    var arr: [n]usize = undefined;
    for (0..n) |i| {
        arr[i] = bucket_to_size(i);
    }
    return arr;
}

const Block = struct {
    next: ?*Block,
};

/// Lock-free MPSC freelist for remote frees on a slab.
///
/// Packs a state, block count, and 23-bit chunk-relative head/tail block
/// offsets into a word so that the whole list and its count can be detached in
/// O(1).
///
/// The state represents the following:
///
/// * Normal: remote threads push to this slab's remote freelist
/// * Delayed: slab is full, should push to `delayed_free`
/// * Delaying: a remote thread is currently pushing to `delayed_free`,
///   which prevents the owning heap from being destroyed mid-push.
///
const ThreadFreeList = struct {
    value: std.atomic.Value(u64),

    pub const State = enum(u2) {
        normal = 0,
        delayed = 1,
        delaying = 2,
    };

    const Offset = u23;

    const Packed = bitpack struct(u64) {
        state: State = .normal,
        count: u16 = 0,
        head_off: Offset = 0,
        tail_off: Offset = 0,

        pub fn from(val: u64) Packed {
            return @bitCast(val);
        }
    };

    pub const Spliced = struct {
        head: *Block,
        tail: *Block,
        count: u16,
    };

    pub const empty: ThreadFreeList = .{ .value = .init(0) };

    fn encode_block(chunk_base: usize, block: *Block) Offset {
        const addr = @intFromPtr(block);
        assert(addr > chunk_base and addr < chunk_base + chunk_size);
        assert((addr & (min_block_size - 1)) == 0);
        return @intCast((addr - chunk_base) >> direct_shift);
    }

    fn decode_block(chunk_base: usize, off: Offset) *Block {
        assert(off != 0);
        return @ptrFromInt(chunk_base + (@as(usize, off) << direct_shift));
    }

    fn decode_opt_block(chunk_base: usize, off: Offset) ?*Block {
        if (off == 0) return null;
        return @ptrFromInt(chunk_base + (@as(usize, off) << direct_shift));
    }

    /// Owner transition when a slab gets full, try to go normal -> delayed.
    ///
    /// Returns false if remote frees are already pending (so the slab must stay
    /// partial).
    pub fn try_mark_delayed(self: *ThreadFreeList) bool {
        var old_raw = self.value.load(.monotonic);

        while (true) {
            const old: Packed = @bitCast(old_raw);
            if (old.head_off != 0) {
                // There were frees in the meantime, slab should stay partial.
                return false;
            }

            if (old.state == .delaying) {
                // Delaying, wait for a bit.
                std.atomic.spinLoopHint();
                old_raw = self.value.load(.monotonic);
                continue;
            }

            if (old.state == .delayed) {
                // Someone beat us to it somehow.
                return true;
            }

            assert(old.count == 0 and old.tail_off == 0);
            const new: Packed = .{ .state = .delayed };

            old_raw = self.value.cmpxchgWeak(
                old_raw,
                @bitCast(new),
                .acq_rel,
                .monotonic,
            ) orelse return true;
        }
    }

    /// Owner transition when moving a slab out of full or abandoning, goes
    /// delayed -> normal.
    pub fn clear_delayed(self: *ThreadFreeList) void {
        var old_raw = self.value.load(.monotonic);

        while (true) {
            const old: Packed = @bitCast(old_raw);
            if (old.state != .delayed) {
                // Delaying or already normal, we're done.
                return;
            }

            var new = old;
            new.state = .normal;
            old_raw = self.value.cmpxchgWeak(
                old_raw,
                @bitCast(new),
                .acq_rel,
                .monotonic,
            ) orelse return;
        }
    }

    /// Remote transition after pushing onto the delayed free list, goes
    /// delaying -> normal.
    pub fn finish_delaying(self: *ThreadFreeList) void {
        var old_raw = self.value.load(.monotonic);

        while (true) {
            const old: Packed = @bitCast(old_raw);
            assert(old.state == .delaying);
            var new = old;
            new.state = .normal;
            old_raw = self.value.cmpxchgWeak(
                old_raw,
                @bitCast(new),
                .release,
                .monotonic,
            ) orelse return;
        }
    }

    /// Called when a slab was abandoned while the thread held delaying.
    /// Push `block` onto this list and go delaying -> normal atomically.
    pub fn finish_delaying_push(
        self: *ThreadFreeList,
        chunk_base: usize,
        block: *Block,
    ) void {
        const block_off = encode_block(chunk_base, block);
        var old_raw = self.value.load(.monotonic);

        while (true) {
            const old: Packed = @bitCast(old_raw);
            assert(old.state == .delaying);
            block.next = decode_opt_block(chunk_base, old.head_off);

            const new: Packed = .{
                .state = .normal,
                .count = old.count + 1,
                .head_off = block_off,
                .tail_off = if (old.head_off == 0) block_off else old.tail_off,
            };

            old_raw = self.value.cmpxchgWeak(
                old_raw,
                @bitCast(new),
                .release,
                .monotonic,
            ) orelse return;
        }
    }

    /// Push a remotely freed block.
    ///
    /// Returns true if pushed to this list, or false if the slab was marked
    /// delayed (now delaying) and the caller must check owner and either
    /// push to `delayed_free` & `finish_delaying` or call
    /// `finish_delaying_push`.
    pub fn push(
        self: *ThreadFreeList,
        chunk_base: usize,
        block: *Block,
    ) bool {
        const block_off = encode_block(chunk_base, block);
        var old_raw = self.value.load(.monotonic);

        while (true) {
            const old: Packed = @bitCast(old_raw);
            switch (old.state) {
                .normal => {
                    block.next = decode_opt_block(chunk_base, old.head_off);
                    const new: Packed = .{
                        .state = .normal,
                        .count = old.count + 1,
                        .head_off = block_off,
                        .tail_off = if (old.head_off == 0)
                            block_off
                        else
                            old.tail_off,
                    };
                    old_raw = self.value.cmpxchgWeak(
                        old_raw,
                        @bitCast(new),
                        .release,
                        .monotonic,
                    ) orelse return true;
                },
                .delayed => {
                    // We're freeing on a full slab.
                    // Put the list in the 'delaying' state.
                    @branchHint(.unlikely);
                    var new = old;
                    new.state = .delaying;
                    old_raw = self.value.cmpxchgWeak(
                        old_raw,
                        @bitCast(new),
                        .acq_rel,
                        .monotonic,
                    ) orelse return false;
                },
                .delaying => {
                    // Another thread is currently doing the delaying work, wait
                    // until he's done and then hopefully continue in normal.
                    std.atomic.spinLoopHint();
                    old_raw = self.value.load(.monotonic);
                },
            }
        }
    }

    /// Detach the entire free list atomically.
    pub fn splice(self: *ThreadFreeList, chunk_base: usize) ?Spliced {
        var old_raw = self.value.load(.monotonic);
        while (true) {
            const old: Packed = @bitCast(old_raw);
            if (old.head_off == 0) return null;

            // Ensure we keep the old state bits while clearing the other fields.
            const new: Packed = .{ .state = old.state };

            old_raw = self.value.cmpxchgWeak(
                old_raw,
                @bitCast(new),
                .acquire,
                .monotonic,
            ) orelse return .{
                .head = decode_block(chunk_base, old.head_off),
                .tail = decode_block(chunk_base, old.tail_off),
                .count = old.count,
            };
        }
    }

    /// Wait for the 'delaying' state to finish.
    pub fn wait_not_delaying(self: *ThreadFreeList) void {
        while (Packed.from(self.value.load(.acquire)).state == .delaying) {
            std.atomic.spinLoopHint();
        }
    }

    pub fn is_empty(self: *const ThreadFreeList) bool {
        return Packed.from(self.value.load(.monotonic)).head_off == 0;
    }
};

/// A slab is a contiguous region of memory carved into fixed-size blocks
/// (called a "page" in mimalloc parlance).
const Slab = struct {
    const cache_line = std.atomic.cache_line;

    /// Cache line 0 - owned by owner thread.
    const Local = struct {
        /// Active freelist popped on the allocation fast path.
        free: ?*Block,

        /// Thread-local frees accumulated before migrating into `free`.
        local_free: ?*Block,

        /// Intrusive link in `Heap.slabs[bin]`.
        list_node: std.DoublyLinkedList.Node = .{},

        /// Address of the next uninitialized block to lazily carve.
        extend_ptr: usize,

        /// Number of blocks currently allocated.
        used: u16,

        /// Number of uninitialized blocks remaining.
        extend_remaining: u16,

        /// Number of blocks to initialize per lazy extend batch.
        extend_batch: u16,

        /// Whether this slab is currently full and linked in `Heap.bin_full`.
        in_full: bool,
    };

    /// Cache line 1 - remote state and colder fields.
    const Remote = struct {
        /// Remote free list.
        thread_free: ThreadFreeList,

        /// Owning heap, if any.
        owner: std.atomic.Value(?*Heap),

        /// Base address of the first block in this slab.
        base: usize,

        /// Size of each block in bytes.
        block_size: u32,

        /// Total number of blocks in this slab.
        capacity: u16,

        /// Index of this slice into `chunk.slabs()`.
        index: SliceIdx,

        /// Number of 64 KiB slices owned by this slab (1, 8, or 64).
        slice_count: u8,

        /// Offset back to the head slice of a multi-slice slab.
        slice_offset: u8,
    };

    local: Local align(cache_line),
    remote: Remote align(cache_line),

    comptime {
        assert(@sizeOf(Local) <= cache_line);
        assert(@sizeOf(Remote) <= cache_line);
        assert(@sizeOf(Slab) == 2 * cache_line);
        assert(@alignOf(Slab) == cache_line);
        assert(@offsetOf(Slab, "local") / cache_line !=
            @offsetOf(Slab, "remote") / cache_line);
    }

    const extend_batch_min = 1;

    pub fn from_list_node(node: *std.DoublyLinkedList.Node) *Slab {
        const local: *Local = @fieldParentPtr("list_node", node);
        const aligned: *align(cache_line) Local = @alignCast(local);
        return @fieldParentPtr("local", aligned);
    }

    pub fn init(
        self: *Slab,
        data: usize,
        slab_size: usize,
        block_size: usize,
        slice_count: u8,
    ) void {
        const batch_bytes = std.heap.pageSize();
        const capacity: u16 = @intCast(slab_size / block_size);
        self.local = .{
            .free = null,
            .local_free = null,
            .list_node = .{},
            .extend_ptr = data,
            .used = 0,
            .extend_remaining = capacity,
            .extend_batch = @intCast(
                @min(@max(batch_bytes / block_size, extend_batch_min), capacity),
            ),
            .in_full = false,
        };

        assert(self.remote.thread_free.value.load(.monotonic) == 0);
        self.remote.thread_free.value.store(0, .monotonic);
        self.remote.base = data;
        self.remote.block_size = @intCast(block_size);
        self.remote.capacity = capacity;
        self.remote.slice_count = slice_count;
        self.remote.slice_offset = 0;
    }

    /// Lazily initialize one page's worth of blocks into `free`.
    /// We do this whole 'extend' mechanism as to avoid faulting in too many
    /// pages at once which would be bad for RSS, TLB and cache (wow!).
    pub fn extend_free(self: *Slab) void {
        if (self.local.extend_remaining == 0) {
            // Nothing left.
            return;
        }

        const count: u16 = @min(
            self.local.extend_batch,
            self.local.extend_remaining,
        );

        const block_size: usize = self.remote.block_size;

        var head: ?*Block = self.local.free;
        var i: usize = count;

        while (i > 0) {
            i -= 1;
            const block: *Block = @ptrFromInt(
                self.local.extend_ptr + i * block_size,
            );
            block.next = head;
            head = block;
        }

        self.local.free = head;
        self.local.extend_ptr += count * block_size;
        self.local.extend_remaining -= count;
    }
};

const Chunk = struct {
    link: std.DoublyLinkedList.Node = .{},

    /// Bitmap of available 64 KiB slices (1 = free).
    free_slabs: u64,

    /// Bitmap of free slices awaiting OS decommit.
    purge_mask: u64,

    /// Deadline for when `purge_mask` becomes eligible for OS decommit.
    purge_expire_ms: i64,

    /// Whether this chunk has been abandoned by its owner heap.
    abandoned: bool,

    const slabs_offset = std.mem.alignForward(
        usize,
        @sizeOf(Chunk),
        @alignOf(Slab),
    );

    const metadata_size = slabs_offset + slices_per_chunk * @sizeOf(Slab);

    comptime {
        assert(metadata_size < slice_size);
    }

    pub inline fn slabs(self: *Chunk) *[slices_per_chunk]Slab {
        return @ptrFromInt(@intFromPtr(self) + slabs_offset);
    }

    pub inline fn slab_at(self: *Chunk, idx: usize) *Slab {
        return &self.slabs()[idx];
    }
};

/// Global pool of chunks abandoned by unregistered heaps that still had live
/// allocations held by other threads.
const AbandonedPool = struct {
    // XXX: is there a better way to do this?
    // Right now there is one big abandoned pool which is locked by a spinlock,
    // this is most likely not optimal, but then again abandonment shouldn't be
    // *that* common, so maybe this is alright.
    lock: std.atomic.Mutex = .unlocked,
    count: std.atomic.Value(usize) = .init(0),
    chunks: std.DoublyLinkedList = .{},

    pub inline fn has_chunks(self: *const AbandonedPool) bool {
        return self.count.load(.monotonic) != 0;
    }

    /// Abandon a list of chunks.
    pub fn push_list(
        self: *AbandonedPool,
        list: *std.DoublyLinkedList,
        count: usize,
    ) void {
        if (list.first == null) return;

        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();

        self.chunks.concatByMoving(list);

        // Note: This is safe to do as the count write is protected by the lock,
        // so we get no TOCTOU between count.load() and count.store().
        self.count.store(self.count.load(.monotonic) + count, .monotonic);
    }

    pub fn pop(self: *AbandonedPool) ?*Chunk {
        if (!self.has_chunks()) return null;

        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
        defer self.lock.unlock();

        const node = self.chunks.popFirst() orelse return null;
        self.count.store(self.count.load(.monotonic) - 1, .monotonic);

        return @fieldParentPtr("link", node);
    }
};

var abandoned_pool: AbandonedPool = .{};

/// Sentinel slab so the fast path only has to check `slab.local.free != null`.
var empty_slab: Slab = .{
    .local = .{
        .free = null,
        .local_free = null,
        .list_node = .{},
        .extend_ptr = 0,
        .used = 0,
        .extend_remaining = 0,
        .extend_batch = 0,
        .in_full = false,
    },
    .remote = .{
        .thread_free = .empty,
        .owner = .init(null),
        .base = 0,
        .block_size = 0,
        .capacity = 0,
        .index = 0,
        .slice_count = 0,
        .slice_offset = 0,
    },
};

/// Per-thread heap managing slabs and chunks.
pub const Heap = struct {
    /// Number of size-class bins, this covers 8 B .. 512 KiB.
    const num_bins = size_to_bucket(large_size_max) + 1;

    const bin_full = num_bins;
    const num_slab_lists = bin_full + 1;

    comptime {
        assert(bucket_to_size(num_bins - 1) == large_size_max);
    }

    const bin_sizes: [num_bins]usize = generate_generic_sizes(num_bins);

    /// Contiguous range [start, start + len) of `slabs_direct` entries that
    /// map to a given bin.
    const DirectRange = struct { start: u8, len: u8 };

    const direct_ranges: [num_bins]DirectRange = blk: {
        var ranges: [num_bins]DirectRange = @splat(.{ .start = 0, .len = 0 });
        for (0..num_bins) |b| {
            const cur_size = bin_sizes[b];
            if (cur_size > direct_slab_max) break;

            const first: usize = if (b == 0)
                0
            else
                (bin_sizes[b - 1] >> direct_shift) + 1;

            const last: usize = cur_size >> direct_shift;
            ranges[b] = .{
                .start = @intCast(first),
                .len = @intCast(last - first + 1),
            };
        }
        break :blk ranges;
    };

    /// Direct slab lookup table for sizes `0..=direct_slab_max`.
    slabs_direct: [direct_slab_count]*Slab,

    /// Lists of slabs for each size bin plus the full bin.
    slabs: [num_slab_lists]std.DoublyLinkedList,

    /// Chunks that still have at least one free slab.
    chunks: std.DoublyLinkedList,

    /// One cached empty 4 MiB chunk kept as to avoid thrashing the on the OS
    /// page allocator.
    cached_chunk: ?*Chunk,

    /// Earliest purge deadline across all chunks.
    next_purge_ms: i64,

    /// Counter for periodic bin sweeps.
    generic_count: u32,

    /// Next bin to sweep on the periodic heartbeat.
    collect_cursor: u8,

    /// Remote frees targeting full slabs are routed here so the owning thread
    /// notices them and moves those slabs back out of the full bin.
    delayed_free: std.atomic.Value(?*Block),

    /// Sweep one partial bin every N slow-path refills.
    const collect_heartbeat_interval: u32 = 256;

    comptime {
        assert(std.math.isPowerOfTwo(collect_heartbeat_interval));
        assert(num_bins <= std.math.maxInt(u8));
    }

    pub fn init() Heap {
        return .{
            .slabs_direct = @splat(&empty_slab),
            .slabs = @splat(.{}),
            .chunks = .{},
            .cached_chunk = null,
            .next_purge_ms = 0,
            .generic_count = 0,
            .collect_cursor = 0,
            .delayed_free = .init(null),
        };
    }

    /// Create a new chunk.
    fn create_chunk(self: *Heap) Allocator.Error!*Chunk {
        var inherited_purge: u64 = 0;
        var inherited_expire: i64 = 0;

        const chunk: *Chunk = if (self.cached_chunk) |cached| blk: {
            // Already got one cached, just return it.
            self.cached_chunk = null;
            inherited_purge = cached.purge_mask;
            inherited_expire = cached.purge_expire_ms;
            break :blk cached;
        } else blk: {
            // Nope, need to create one.
            const raw = try std.heap.page_allocator.alignedAlloc(
                u8,
                .fromByteUnits(chunk_size),
                chunk_size,
            );
            break :blk @ptrCast(raw.ptr);
        };

        chunk.* = .{
            .link = .{},
            .free_slabs = all_slices_mask,
            .purge_mask = inherited_purge,
            .purge_expire_ms = inherited_expire,
            .abandoned = false,
        };

        for (chunk.slabs(), 0..) |*s, i| {
            s.* = .{
                .local = .{
                    .free = null,
                    .local_free = null,
                    .list_node = .{},
                    .extend_ptr = 0,
                    .used = 0,
                    .extend_remaining = 0,
                    .extend_batch = 0,
                    .in_full = false,
                },
                .remote = .{
                    .thread_free = .empty,
                    .owner = .init(self),
                    .base = 0,
                    .block_size = 0,
                    .capacity = 0,
                    .index = @intCast(i),
                    .slice_count = 0,
                    .slice_offset = 0,
                },
            };
        }
        return chunk;
    }

    /// Adopt an abandoned chunk.
    fn adopt_chunk(self: *Heap, chunk: *Chunk) void {
        assert(chunk.abandoned);

        chunk.abandoned = false;
        chunk.link = .{};
        chunk.purge_mask = 0;
        chunk.purge_expire_ms = 0;

        // I'm the owner now.
        for (chunk.slabs()) |*s| {
            s.remote.owner.store(self, .release);
        }

        // Reclaim empty slabs and move partial slabs into this heap.
        var live_mask = ~chunk.free_slabs;

        while (live_mask != 0) {
            const idx: SliceIdx = @intCast(@ctz(live_mask));
            const slab = chunk.slab_at(idx);

            assert(slab.remote.slice_offset == 0);

            const mask = slice_mask(slab.remote.slice_count, idx);
            live_mask &= ~mask;

            // Drain all thread frees associated with it.
            drain_thread_free(slab);

            if (slab.local.used == 0) {
                // This slab is free and should be purged eventually.
                chunk.free_slabs |= mask;
                chunk.purge_mask |= mask;
                continue;
            }

            // Try to collect local frees, if any.
            if (slab.local.free == null and slab.local.local_free != null) {
                slab.local.free = slab.local.local_free;
                slab.local.local_free = null;
            }

            const b = size_to_bucket(slab.remote.block_size);

            if (slab.local.free == null and
                slab.local.extend_remaining == 0 and
                slab.remote.thread_free.try_mark_delayed())
            {
                // Slab is full, mark it as such.
                self.slabs[bin_full].append(&slab.local.list_node);
                slab.local.in_full = true;
            } else {
                // Put it in our partial list.
                self.slabs[b].append(&slab.local.list_node);
                slab.local.in_full = false;
            }
        }
    }

    // Return the number of slices for a given block size.
    fn slices_for_block_size(block_size: usize) u8 {
        if (block_size <= small_slab_size_max) return 1;
        if (block_size <= medium_slab_size_max) return medium_slab_slices;

        return slices_per_chunk;
    }

    fn slice_mask(slices: u8, idx: SliceIdx) u64 {
        return switch (slices) {
            1 => @as(u64, 1) << idx,
            medium_slab_slices => @as(u64, 0xFF) << idx,
            slices_per_chunk => all_slices_mask,
            else => unreachable,
        };
    }

    /// Find a 8-slice (512 KiB) free span in `mask` using funky SWAR bit ops.
    /// Returns the starting slice index if found.
    fn find_free_8(mask: u64) ?SliceIdx {
        var m = mask;
        m &= m >> 1;
        m &= m >> 2;
        m &= m >> 4;
        m &= 0x0101_0101_0101_0101;
        if (m == 0) return null;
        return @intCast(@ctz(m));
    }

    fn init_slab_slices(chunk: *Chunk, idx: SliceIdx, slices: u8) *Slab {
        const head = chunk.slab_at(idx);
        head.remote.slice_offset = 0;

        for (1..slices) |off| {
            chunk.slab_at(idx + off).remote.slice_offset = @intCast(off);
        }

        return head;
    }

    fn try_alloc_slab_from_chunks(self: *Heap, slices: u8) ?*Slab {
        if (slices == 1) {
            // Get the first in the free list.
            const node = self.chunks.first orelse return null;
            const chunk: *Chunk = @fieldParentPtr("link", node);

            assert(chunk.free_slabs != 0);

            const idx: SliceIdx = @intCast(@ctz(chunk.free_slabs));
            const mask = @as(u64, 1) << idx;

            chunk.free_slabs &= ~mask;
            chunk.purge_mask &= ~mask;

            if (chunk.free_slabs == 0) {
                // Chunk is now fully used.
                assert(chunk.purge_mask == 0);
                self.chunks.remove(node);
            }

            const slab = chunk.slab_at(idx);
            slab.remote.slice_offset = 0;
            return slab;
        } else if (slices == medium_slab_slices) {
            var node_opt = self.chunks.first;

            // Try finding a contiguous span to fit the allocation.
            while (node_opt) |node| : (node_opt = node.next) {
                const chunk: *Chunk = @fieldParentPtr("link", node);

                if (find_free_8(chunk.free_slabs)) |idx| {
                    const mask = @as(u64, 0xFF) << idx;

                    chunk.free_slabs &= ~mask;
                    chunk.purge_mask &= ~mask;

                    if (chunk.free_slabs == 0) {
                        assert(chunk.purge_mask == 0);
                        self.chunks.remove(node);
                    }
                    return init_slab_slices(chunk, idx, medium_slab_slices);
                }
            }
        }
        return null;
    }

    /// Try to adopt an abandoned chunk.
    /// Return true if an orphan chunk was found and was adopted.
    fn try_adopt_chunk(self: *Heap) bool {
        const chunk = abandoned_pool.pop() orelse return false;
        self.adopt_chunk(chunk);

        if (chunk.free_slabs == all_slices_mask) {
            // This chunk is all free. Keep it in store if we have the space,
            // or just give it back to the OS.
            const pm = chunk.purge_mask;
            chunk.purge_mask = 0;

            if (self.cached_chunk == null) {
                self.cached_chunk = chunk;
                if (pm != 0) self.schedule_purge(chunk, pm);
            } else {
                const raw: [*]align(chunk_size) u8 = @ptrCast(@alignCast(chunk));
                std.heap.page_allocator.free(raw[0..chunk_size]);
            }
            return true;
        }

        if (chunk.free_slabs != 0) {
            self.chunks.append(&chunk.link);

            if (chunk.purge_mask != 0) {
                const pm = chunk.purge_mask;
                chunk.purge_mask = 0;
                self.schedule_purge(chunk, pm);
            }
        }

        return true;
    }

    /// Initialize a new slab.
    fn init_slab(self: *Heap, b: usize, slices: u8, new_slab: *Slab) *Slab {
        const block_size = bin_sizes[b];
        const chunk_base = @intFromPtr(chunk_for(new_slab));

        var slab_size = slices * slice_size;
        var data = chunk_base + new_slab.remote.index * slice_size;

        if (new_slab.remote.index == 0) {
            // This is the first slab in the chunk, ensure we don't step on
            // metadata.
            data += Chunk.metadata_size;
            slab_size -= Chunk.metadata_size;
        }

        const aligned_data = std.mem.alignForward(usize, data, align_max);
        slab_size -= aligned_data - data;

        new_slab.init(aligned_data, slab_size, block_size, slices);
        new_slab.extend_free();

        self.slabs[b].prepend(&new_slab.local.list_node);
        return new_slab;
    }

    /// Try to get a slab with free space for a given bin, otherwise return
    /// null.
    fn find_slab_in_bin(self: *Heap, b: usize) ?*Slab {
        var node_opt = self.slabs[b].first;

        const sl = blk: while (node_opt) |node| {
            const next = node.next;
            const slab = Slab.from_list_node(node);

            // Try finding memory in this order:
            //
            // 1. Check local free list, if nothing in there, then collect from
            // the remote free list.
            //
            // 2. If there's still nothing, try to see if we can get more pages
            // we've reserved earlier from the OS
            //
            // 3. Otherwise, move the slab to the full list.

            // 1.
            if (slab.local.free == null) collect_lists(slab);

            // 2.
            if (slab.local.free == null) slab.extend_free();

            if (slab.local.free != null) {
                break :blk slab;
            }

            // 3.
            if (!self.try_move_slab_to_full(b, slab)) {
                // If this failed, this likely means that someone else freed
                // memory in the meantime, so try to get it from that.
                collect_lists(slab);

                if (slab.local.free != null) {
                    break :blk slab;
                }
            }
            node_opt = next;
        } else null;

        const slab = sl orelse return null;

        if (self.slabs[b].first != &slab.local.list_node) {
            // Move the slab back to the beginning of the free list
            // so we stay hot in cache and allocate from it again.
            self.slabs[b].remove(&slab.local.list_node);
            self.slabs[b].prepend(&slab.local.list_node);
        }

        return slab;
    }

    /// Get a slab with free space for a given bin, otherwise allocate a
    /// new one.
    fn get_slab_for_bin(self: *Heap, b: usize) Allocator.Error!*Slab {
        if (self.find_slab_in_bin(b)) |slab| return slab;

        const slices = slices_for_block_size(bin_sizes[b]);
        if (self.try_alloc_slab_from_chunks(slices)) |new_slab| {
            return self.init_slab(b, slices, new_slab);
        }

        // Before asking the OS for a new 4 MiB chunk, try adopting abandoned
        // chunks which may give us partial slabs for this bin or free slices.
        //
        // Try not to do this too many times otherwise we'd spend our entire
        // time here.
        if (self.cached_chunk == null and abandoned_pool.has_chunks()) {
            var attempts: usize = 0;

            while (attempts < 4) : (attempts += 1) {
                if (!self.try_adopt_chunk()) break;

                if (self.find_slab_in_bin(b)) |slab| return slab;

                if (self.try_alloc_slab_from_chunks(slices)) |new_slab| {
                    return self.init_slab(b, slices, new_slab);
                }
                if (self.cached_chunk != null) break;
            }
        }

        // Nope, allocate a new chunk and carve a slab from it.
        const chunk = try self.create_chunk();
        const mask = slice_mask(slices, 0);

        chunk.free_slabs &= ~mask;
        chunk.purge_mask &= ~mask;

        if (chunk.free_slabs != 0) {
            self.chunks.append(&chunk.link);

            if (chunk.purge_mask != 0) {
                if (self.next_purge_ms == 0 or
                    chunk.purge_expire_ms < self.next_purge_ms)
                {
                    self.next_purge_ms = chunk.purge_expire_ms;
                }
            }
        } else {
            assert(chunk.purge_mask == 0);
        }

        const new_slab = init_slab_slices(chunk, 0, slices);
        return self.init_slab(b, slices, new_slab);
    }

    /// Clear a chunk's purge mask and purge all memory from it.
    fn purge_chunk_slices(chunk: *Chunk) void {
        var mask = chunk.purge_mask;
        if (mask == 0) return;

        chunk.purge_mask = 0;

        const chunk_base = @intFromPtr(chunk);
        const page_size = std.heap.pageSize();

        // Go through all slices we have to purge.
        while (mask != 0) {
            const start_idx: SliceIdx = @intCast(@ctz(mask));
            const shifted = mask >> start_idx;
            const run_len = @ctz(~shifted);

            // Clear the lowest contiguous run of ones.
            mask = (shifted & (shifted +% 1)) << start_idx;

            var start_addr = chunk_base + start_idx * slice_size;
            const end_addr = start_addr + run_len * slice_size;

            // Ensure we don't purge the metadata at the start of slice 0.
            if (start_idx == 0) {
                start_addr = std.mem.alignForward(
                    usize,
                    chunk_base + Chunk.metadata_size,
                    page_size,
                );
            }

            if (end_addr > start_addr) {
                os_purge(start_addr, end_addr - start_addr);
            }
        }
    }

    /// Schedule a purge to happen on `mask` in 10ms.
    fn schedule_purge(self: *Heap, chunk: *Chunk, mask: u64) void {
        if (chunk.purge_mask == 0) {
            const expire = now_ms() + purge_delay_ms;

            chunk.purge_expire_ms = expire;

            if (self.next_purge_ms == 0 or expire < self.next_purge_ms) {
                self.next_purge_ms = expire;
            }
        }
        chunk.purge_mask |= mask;
    }

    /// Purge memory across all chunks.
    /// If force is set, this will purge all chunks unconditionally of whether
    /// or not they were old enough to be purged.
    fn try_purge(self: *Heap, force: bool) void {
        if (self.next_purge_ms == 0) return;

        const now = if (force) std.math.maxInt(i64) else now_ms();
        if (!force and now < self.next_purge_ms) return;

        var earliest: i64 = 0;
        var node_opt = self.chunks.first;

        while (node_opt) |node| : (node_opt = node.next) {
            const chunk: *Chunk = @fieldParentPtr("link", node);
            if (chunk.purge_mask == 0) continue;

            if (force or now >= chunk.purge_expire_ms) {
                // This chunk has expired, purge it.
                purge_chunk_slices(chunk);
            } else if (earliest == 0 or chunk.purge_expire_ms < earliest) {
                earliest = chunk.purge_expire_ms;
            }
        }

        // Do the same as above on the cached chunk.
        if (self.cached_chunk) |cached| {
            if (cached.purge_mask != 0) {
                if (force or now >= cached.purge_expire_ms) {
                    purge_chunk_slices(cached);
                } else if (earliest == 0 or cached.purge_expire_ms < earliest) {
                    earliest = cached.purge_expire_ms;
                }
            }
        }

        self.next_purge_ms = earliest;
    }

    fn free_chunk(self: *Heap, chunk: *Chunk) void {
        if (self.cached_chunk == null) {
            self.cached_chunk = chunk;

            // If those slices aren't used within 10ms, purge them.
            self.schedule_purge(chunk, all_slices_mask);
            return;
        }

        const raw: [*]align(chunk_size) u8 = @ptrCast(@alignCast(chunk));
        std.heap.page_allocator.free(raw[0..chunk_size]);
    }

    /// Release a slab back to its owning chunk.
    fn release_slab_to_chunk(self: *Heap, slab: *Slab) void {
        const chunk = chunk_for(slab);
        const was_full = chunk.free_slabs == 0;
        const mask = slice_mask(slab.remote.slice_count, slab.remote.index);

        assert((chunk.free_slabs & mask) == 0);

        chunk.free_slabs |= mask;
        if (chunk.free_slabs == all_slices_mask) {
            if (!was_full) {
                self.chunks.remove(&chunk.link);
            }
            self.free_chunk(chunk);
            return;
        }

        if (was_full) {
            self.chunks.append(&chunk.link);
        }

        // If those slices aren't used within 10ms, purge them.
        self.schedule_purge(chunk, mask);
    }

    /// Delete a slab.
    fn retire_slab(self: *Heap, slab: *Slab, force: bool) void {
        assert(slab.local.used == 0);
        const b = size_to_bucket(slab.remote.block_size);

        if (slab.local.in_full) {
            self.slabs[bin_full].remove(&slab.local.list_node);
            slab.local.in_full = false;
            slab.remote.thread_free.clear_delayed();

            if (!force and self.slabs[b].first == null) {
                // Keep one warm slab per bin to avoid thrashing.
                self.slabs[b].append(&slab.local.list_node);
                return;
            }
        } else {
            // Keep one warm slab per bin to avoid thrashing.
            if (!force and self.slabs[b].first == &slab.local.list_node and
                self.slabs[b].last == &slab.local.list_node)
            {
                return;
            }
            self.slabs[b].remove(&slab.local.list_node);
        }

        const r = direct_ranges[b];

        // Update all bins pointing to this slab to the new one (if applicable).
        if (r.len > 0 and self.slabs_direct[r.start] == slab) {
            const replacement: *Slab = if (self.slabs[b].first) |node|
                Slab.from_list_node(node)
            else
                &empty_slab;
            @memset(self.slabs_direct[r.start..][0..r.len], replacement);
        }

        // Give it back to its chunk.
        slab.remote.thread_free.wait_not_delaying();
        assert(slab.remote.thread_free.is_empty());
        self.release_slab_to_chunk(slab);
    }

    /// Try to move a slab from the partial list to the full list.
    /// Returns true on success.
    fn try_move_slab_to_full(self: *Heap, b: usize, slab: *Slab) bool {
        if (slab.local.in_full) return true;
        if (!slab.remote.thread_free.try_mark_delayed()) return false;

        self.slabs[b].remove(&slab.local.list_node);
        self.slabs[bin_full].append(&slab.local.list_node);
        slab.local.in_full = true;
        return true;
    }

    /// Move a slab from the full list to the partial list.
    fn move_slab_from_full_to_partial(self: *Heap, slab: *Slab) void {
        if (!slab.local.in_full) return;

        const bucket = size_to_bucket(slab.remote.block_size);

        self.slabs[bin_full].remove(&slab.local.list_node);
        self.slabs[bucket].append(&slab.local.list_node);
        slab.local.in_full = false;
        slab.remote.thread_free.clear_delayed();
    }

    /// Push to the delayed free list.
    fn push_delayed_free(owner: *Heap, block: *Block) void {
        var head = owner.delayed_free.load(.monotonic);
        while (true) {
            block.next = head;
            head = owner.delayed_free.cmpxchgWeak(
                head,
                block,
                .release,
                .monotonic,
            ) orelse return;
        }
    }

    /// Push to the remote free list.
    fn push_thread_free(chunk_base: usize, slab: *Slab, block: *Block) void {
        if (!slab.remote.thread_free.push(chunk_base, block)) {
            // Couldn't be pushed to the normal free list, now that we own the
            // delaying state, re-check the owner to know what to do.
            if (slab.remote.owner.load(.acquire)) |owner| {
                @branchHint(.likely);
                push_delayed_free(owner, block);
                slab.remote.thread_free.finish_delaying();
            } else {
                // This slab was abandoned in the meantime.
                slab.remote.thread_free.finish_delaying_push(chunk_base, block);
            }
        }
    }

    /// Collect the delayed free list.
    fn collect_delayed_frees(self: *Heap) void {
        if (self.delayed_free.load(.monotonic) == null) return;
        var list = self.delayed_free.swap(null, .acquire);

        // Go through all the delayed frees and handle their slabs approriately.
        // We likely will have to move those slabs to the partial lists again.
        while (list) |block| {
            const next = block.next;
            const slab = slab_for(block);

            // While we're here, drain the remote thread free list.
            drain_thread_free(slab);

            block.next = slab.local.local_free;
            slab.local.local_free = block;
            slab.local.used -= 1;

            if (slab.local.used == 0) {
                @branchHint(.unlikely);

                // This slab is now free, retire it.
                if (slab.local.in_full or slab.local.list_node.prev != null or
                    slab.local.list_node.next != null)
                {
                    @branchHint(.unlikely);
                    self.retire_slab(slab, false);
                }
            } else if (slab.local.in_full) {
                self.move_slab_from_full_to_partial(slab);
            }
            list = next;
        }
    }

    /// Collect the thread free list.
    fn drain_thread_free(slab: *Slab) void {
        const chunk_base = @intFromPtr(chunk_for(slab));
        const spliced = slab.remote.thread_free.splice(chunk_base) orelse
            return;

        slab.local.used -= spliced.count;
        if (slab.local.local_free) |local| {
            spliced.tail.next = local;
        }
        slab.local.local_free = spliced.head;
    }

    /// Do garbage collection on a given bin. If force is set, this will
    /// delete the slabs.
    fn collect_bin(self: *Heap, b: usize, force: bool) void {
        var node_opt = self.slabs[b].first;
        while (node_opt) |node| {
            const next = node.next;
            const slab = Slab.from_list_node(node);
            drain_thread_free(slab);

            if (slab.local.used == 0 and
                (force or slab.local.list_node.prev != null or
                    slab.local.list_node.next != null))
            {
                self.retire_slab(slab, force);
            }
            node_opt = next;
        }
    }

    /// Reclaim remotely-freed blocks and purge idle memory on this heap.
    /// When force is set, also releases all slabs, the cached chunk, and
    /// immediately purges all pending memory.
    pub fn collect(self: *Heap, force: bool) void {
        self.collect_delayed_frees();

        for (0..num_bins) |b| {
            self.collect_bin(b, force);
        }

        if (force) {
            if (self.cached_chunk) |cached| {
                self.cached_chunk = null;
                const raw: [*]align(chunk_size) u8 = @ptrCast(
                    @alignCast(cached),
                );

                std.heap.page_allocator.free(raw[0..chunk_size]);
            }
        }
        self.try_purge(force);
    }

    /// Reclaim all empty memory and abandon any chunks that still have live
    /// blocks held by other threads.
    /// This must be called before the thread exits or before destroying a Heap
    /// instance.
    pub fn deinit(self: *Heap) void {
        // 1. Collect all pending frees and unmap completely empty slabs/chunks.
        self.collect(true);

        // 2. Detach ownership of all remaining live slabs and clear delayed.
        for (0..num_slab_lists) |b| {
            var node_opt = self.slabs[b].first;
            while (node_opt) |node| : (node_opt = node.next) {
                const slab = Slab.from_list_node(node);
                slab.remote.owner.store(null, .release);
                slab.remote.thread_free.clear_delayed();
            }
        }

        // 3. Wait for any pending remote threads that entered delaying before
        //    step 2.
        for (0..num_slab_lists) |b| {
            var node_opt = self.slabs[b].first;
            while (node_opt) |node| : (node_opt = node.next) {
                const slab = Slab.from_list_node(node);
                slab.remote.thread_free.wait_not_delaying();
            }
        }

        // 4. Drain any final blocks pushed to `delayed_free` during steps 2-3.
        // After this point, nothing can reference this heap again.
        if (self.delayed_free.swap(null, .acquire)) |head| {
            var list: ?*Block = head;
            while (list) |block| {
                const next = block.next;
                const slab = slab_for(block);
                block.next = slab.local.local_free;
                slab.local.local_free = block;
                slab.local.used -= 1;
                list = next;
            }
        }

        // 5. Re-sweep all slabs in case step 4 or concurrent frees emptied any.
        for (0..num_slab_lists) |b| {
            var node_opt = self.slabs[b].first;
            while (node_opt) |node| {
                const next = node.next;
                const slab = Slab.from_list_node(node);
                drain_thread_free(slab);
                if (slab.local.used == 0) {
                    self.retire_slab(slab, true);
                }
                node_opt = next;
            }
        }

        // Get rid of our cached chunk.
        if (self.cached_chunk) |cached| {
            self.cached_chunk = null;
            const raw: [*]align(chunk_size) u8 = @ptrCast(@alignCast(cached));
            std.heap.page_allocator.free(raw[0..chunk_size]);
        }

        // 6. Unlink remaining live slabs and abandon their chunks into the
        //    global pool.
        var to_abandon: std.DoublyLinkedList = .{};
        var count: usize = 0;

        for (0..num_slab_lists) |b| {
            while (self.slabs[b].popFirst()) |node| {
                const slab = Slab.from_list_node(node);
                slab.local.in_full = false;
                slab.local.list_node = .{};

                const chunk = chunk_for(slab);
                if (!chunk.abandoned) {
                    chunk.abandoned = true;
                    for (chunk.slabs()) |*s| {
                        if (s.remote.owner.load(.monotonic) != null) {
                            s.remote.owner.store(null, .monotonic);
                        }
                    }
                    if (chunk.free_slabs != 0) {
                        self.chunks.remove(&chunk.link);
                    }
                    chunk.purge_mask = chunk.free_slabs;
                    purge_chunk_slices(chunk);
                    to_abandon.append(&chunk.link);
                    count += 1;
                }
            }
        }
        assert(self.chunks.first == null);

        if (to_abandon.first != null) {
            abandoned_pool.push_list(&to_abandon, count);
        }

        // This shouldn't be used again.
        self.* = undefined;
    }

    /// Return a `std.mem.Allocator` backed by this Heap.
    pub fn allocator(self: *Heap) Allocator {
        return .{
            .ptr = self,
            .vtable = &heap_vtable,
        };
    }

    inline fn alloc(self: *Heap, size: usize) Allocator.Error![*]u8 {
        assert(size <= large_size_max);

        if (size <= direct_slab_max) {
            @branchHint(.likely);

            const slab = self.slabs_direct[
                (size + min_block_size - 1) >> direct_shift
            ];

            if (slab.local.free) |block| {
                @branchHint(.likely);

                slab.local.free = block.next;
                slab.local.used += 1;
                return @ptrCast(block);
            }
        }

        return self.alloc_generic(size);
    }

    /// The alloc slow path. This gets called once in a while when local_free is
    /// empty to do a bunch of slower operations, including collecting unused
    /// memory that's laying around.
    fn alloc_generic(self: *Heap, size: usize) Allocator.Error![*]u8 {
        self.collect_delayed_frees();
        self.generic_count +%= 1;

        if ((self.generic_count & (collect_heartbeat_interval - 1)) == 0) {
            @branchHint(.unlikely);

            // Once in a while, walk to a new bin and collect memory from it.
            self.collect_bin(self.collect_cursor, false);
            const next_bin = self.collect_cursor + 1;

            self.collect_cursor = if (next_bin == num_bins)
                0
            else
                next_bin;
        }

        if (self.next_purge_ms != 0) {
            @branchHint(.unlikely);
            self.try_purge(false);
        }

        const b = size_to_bucket(size);
        const slab = try self.get_slab_for_bin(b);
        self.update_direct(b, slab);

        const block = slab.local.free.?;
        slab.local.free = block.next;
        slab.local.used += 1;
        return @ptrCast(block);
    }

    fn update_direct(self: *Heap, b: usize, slab: *Slab) void {
        const r = direct_ranges[b];
        if (r.len == 0) return;
        @memset(self.slabs_direct[r.start..][0..r.len], slab);
    }

    /// Collect all free memory from our lists.
    fn collect_lists(slab: *Slab) void {
        assert(slab.local.free == null);

        // Thread-local frees.
        if (slab.local.local_free) |local| {
            slab.local.free = local;
            slab.local.local_free = null;
        }

        // Pending remote frees.
        const chunk_base = @intFromPtr(chunk_for(slab));
        if (slab.remote.thread_free.splice(chunk_base)) |spliced| {
            slab.local.used -= spliced.count;
            if (slab.local.free) |free_head| {
                spliced.tail.next = free_head;
            }
            slab.local.free = spliced.head;
        }
    }

    inline fn chunk_for(ptr: *anyopaque) *Chunk {
        return @ptrFromInt(@intFromPtr(ptr) & ~(chunk_size - 1));
    }

    fn slab_for(ptr: *anyopaque) *Slab {
        const chunk = chunk_for(ptr);
        const idx = (@intFromPtr(ptr) & (chunk_size - 1)) >> slice_shift;
        const slab = chunk.slab_at(idx);
        const off = slab.remote.slice_offset;

        if (off != 0) {
            @branchHint(.unlikely);
            return chunk.slab_at(idx - off);
        }
        return slab;
    }

    fn free(
        self: *Heap,
        ptr: [*]u8,
        is_small: bool,
        over_aligned: bool,
    ) void {
        const chunk = chunk_for(ptr);
        const idx = (@intFromPtr(ptr) & (chunk_size - 1)) >> slice_shift;

        const slab = if (is_small) blk: {
            @branchHint(.likely);
            const s = chunk.slab_at(idx);
            assert(s.remote.slice_offset == 0);
            break :blk s;
        } else blk: {
            const s = chunk.slab_at(idx);
            break :blk chunk.slab_at(idx - s.remote.slice_offset);
        };

        const block: *Block = if (!over_aligned) blk: {
            @branchHint(.likely);
            break :blk @ptrCast(@alignCast(ptr));
        } else blk: {
            const off = @intFromPtr(ptr) - slab.remote.base;
            break :blk @ptrFromInt(slab.remote.base +
                (off / slab.remote.block_size) *
                    slab.remote.block_size);
        };

        if (slab.remote.owner.load(.monotonic) == self) {
            @branchHint(.likely);

            // Local free.
            block.next = slab.local.local_free;
            slab.local.local_free = block;
            slab.local.used -= 1;

            if (slab.local.used == 0) {
                @branchHint(.unlikely);
                if (slab.local.in_full or slab.local.list_node.prev != null or
                    slab.local.list_node.next != null)
                {
                    @branchHint(.unlikely);
                    self.retire_slab(slab, false);
                }
            } else if (slab.local.in_full) {
                @branchHint(.unlikely);
                self.move_slab_from_full_to_partial(slab);
            }
        } else {
            push_thread_free(@intFromPtr(chunk), slab, block);
        }
    }
};

// -- Allocator Interface ------------------------------------------------------
threadlocal var local_heap: Heap = .init();

const Route = union(enum) {
    os,
    heap: usize,
};

/// Determine whether a request is served by the heap or forwarded to the OS.
fn route_for(len: usize, alignment: Alignment) Route {
    const a = alignment.toByteUnits();

    if (len > large_size_max) return .os;
    if (a <= min_block_size) return .{ .heap = len };
    if (a <= natural_align_max) return .{ .heap = @max(len, natural_align_max) };
    if (a > align_max) return .os;

    const padded = len + a - 1;
    if (padded > large_size_max) return .os;
    return .{ .heap = padded };
}

fn heap_alloc_fn(
    ctx: *anyopaque,
    len: usize,
    alignment: Alignment,
    ret_addr: usize,
) ?[*]u8 {
    const heap: *Heap = @ptrCast(@alignCast(ctx));

    switch (route_for(len, alignment)) {
        .os => return std.heap.page_allocator.rawAlloc(len, alignment, ret_addr),
        .heap => |req| {
            const a = alignment.toByteUnits();
            const raw = heap.alloc(req) catch return null;
            if (a <= natural_align_max) {
                @branchHint(.likely);
                return raw;
            }
            const aligned = std.mem.alignForward(usize, @intFromPtr(raw), a);
            return @ptrFromInt(aligned);
        },
    }
}

fn tls_alloc_fn(
    _: *anyopaque,
    len: usize,
    alignment: Alignment,
    ret_addr: usize,
) ?[*]u8 {
    return heap_alloc_fn(&local_heap, len, alignment, ret_addr);
}

fn resize_fn(
    ctx: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    _ = ctx;

    const old_route = route_for(memory.len, alignment);
    const new_route = route_for(new_len, alignment);

    switch (old_route) {
        .os => switch (new_route) {
            .os => return std.heap.page_allocator.rawResize(
                memory,
                alignment,
                new_len,
                ret_addr,
            ),
            .heap => return false,
        },
        .heap => |old_req| switch (new_route) {
            .os => return false,
            .heap => |new_req| return size_to_bucket(old_req) ==
                size_to_bucket(new_req),
        },
    }
}

fn remap_fn(
    ctx: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    _ = ctx;

    const old_route = route_for(memory.len, alignment);
    const new_route = route_for(new_len, alignment);

    switch (old_route) {
        .os => switch (new_route) {
            .os => return std.heap.page_allocator.rawRemap(
                memory,
                alignment,
                new_len,
                ret_addr,
            ),
            .heap => return null,
        },
        .heap => |old_req| switch (new_route) {
            .os => return null,
            .heap => |new_req| return if (size_to_bucket(old_req) ==
                size_to_bucket(new_req)) memory.ptr else null,
        },
    }
}

fn heap_free_fn(
    ctx: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    ret_addr: usize,
) void {
    const heap: *Heap = @ptrCast(@alignCast(ctx));
    switch (route_for(memory.len, alignment)) {
        .os => std.heap.page_allocator.rawFree(memory, alignment, ret_addr),
        .heap => |req| heap.free(
            memory.ptr,
            req <= small_slab_size_max,
            alignment.toByteUnits() > natural_align_max,
        ),
    }
}

fn tls_free_fn(
    _: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    ret_addr: usize,
) void {
    heap_free_fn(&local_heap, memory, alignment, ret_addr);
}

const heap_vtable: Allocator.VTable = .{
    .alloc = heap_alloc_fn,
    .resize = resize_fn,
    .remap = remap_fn,
    .free = heap_free_fn,
};

/// Tear down the calling thread's TLS heap.
pub fn unregister() void {
    local_heap.deinit();
}

pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = tls_alloc_fn,
        .resize = resize_fn,
        .remap = remap_fn,
        .free = tls_free_fn,
    },
};

fn run_std_allocator_tests(a: Allocator) !void {
    try std.heap.testAllocator(a);
    try std.heap.testAllocatorAligned(a);
    try std.heap.testAllocatorLargeAlignment(a);
    try std.heap.testAllocatorAlignedShrink(a);
}

test Heap {
    var heap: Heap = .init();
    defer heap.deinit();
    try run_std_allocator_tests(heap.allocator());
}

test allocator {
    if (builtin.single_threaded) {
        defer unregister();
        try run_std_allocator_tests(allocator);
    } else {
        const Worker = struct {
            fn run(result: *anyerror!void) void {
                defer unregister();
                result.* = run_std_allocator_tests(allocator);
            }
        };

        var result: anyerror!void = {};
        const thread = try std.Thread.spawn(.{}, Worker.run, .{&result});
        thread.join();
        try result;
    }
}
