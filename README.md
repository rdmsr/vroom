# Vroom - a fast general-purpose memory allocator for zig 🏎️
> Alternative spelling: `vroomalloc`

Vroom is a fast general-purpose allocator (GPA) implementation for zig which implements the `std.mem.Allocator` interface.

It is intended for asymmetric workloads and workloads requiring fast allocations.

Its design is mostly inspired by [mimalloc](https://github.com/microsoft/mimalloc) and is
outlined in detail in source code, read it! (If anything is unclear, feel free to open an issue and I will update the documentation).

## How fast?

Running Andrew Kelley's [Carmen's playground repo](https://github.com/andrewrk/CarmensPlayground/tree/main),
I get the following results on my Ryzen 5 5600X:

```
$ poop "./zig-out/bin/symmetric smp" "./zig-out/bin/symmetric vroom" "./zig-out/bin/symmetric mimalloc"
Benchmark 1 (15 runs): ./zig-out/bin/symmetric smp
  measurement          mean ± σ            min … max           outliers         delta
  wall_time           344ms ± 17.3ms     318ms …  371ms          0 ( 0%)        0%
  peak_rss            400MB ± 17.9MB     373MB …  435MB          0 ( 0%)        0%
  cpu_cycles         6.10G  ± 25.7M     6.05G  … 6.14G           0 ( 0%)        0%
  instructions       14.3G  ±  408K     14.3G  … 14.3G           0 ( 0%)        0%
  cache_references   69.6M  ± 1.23M     67.6M  … 73.1M           1 ( 7%)        0%
  cache_misses       9.97M  ±  301K     9.33M  … 10.4M           0 ( 0%)        0%
  branch_misses      1.70M  ± 41.3K     1.61M  … 1.77M           0 ( 0%)        0%
Benchmark 2 (25 runs): ./zig-out/bin/symmetric vroom
  measurement          mean ± σ            min … max           outliers         delta
  wall_time           203ms ± 6.35ms     193ms …  219ms          0 ( 0%)        ⚡- 41.0% ±  2.3%
  peak_rss            368MB ± 2.12MB     365MB …  371MB          0 ( 0%)        ⚡-  8.1% ±  1.8%
  cpu_cycles         6.15G  ± 14.9M     6.13G  … 6.19G           2 ( 8%)          +  0.7% ±  0.2%
  instructions       14.6G  ± 31.8K     14.6G  … 14.6G           0 ( 0%)        💩+  1.7% ±  0.0%
  cache_references   76.8M  ±  877K     75.4M  … 78.4M           0 ( 0%)        💩+ 10.2% ±  1.0%
  cache_misses       6.66M  ±  171K     6.33M  … 6.92M           0 ( 0%)        ⚡- 33.2% ±  1.5%
  branch_misses      1.48M  ± 6.87K     1.47M  … 1.50M           0 ( 0%)        ⚡- 12.8% ±  1.0%
Benchmark 3 (21 runs): ./zig-out/bin/symmetric mimalloc
  measurement          mean ± σ            min … max           outliers         delta
  wall_time           238ms ± 4.08ms     232ms …  247ms          0 ( 0%)        ⚡- 30.7% ±  2.3%
  peak_rss            362MB ± 1.78MB     356MB …  363MB          5 (24%)        ⚡-  9.6% ±  2.0%
  cpu_cycles         6.88G  ± 37.8M     6.84G  … 7.03G           1 ( 5%)        💩+ 12.7% ±  0.4%
  instructions       15.6G  ±  155K     15.6G  … 15.6G           0 ( 0%)        💩+  9.2% ±  0.0%
  cache_references   94.0M  ± 9.76M     89.8M  …  136M           1 ( 5%)        💩+ 34.9% ±  7.5%
  cache_misses       7.08M  ±  553K     6.43M  … 8.78M           1 ( 5%)        ⚡- 29.0% ±  3.2%
  branch_misses      1.50M  ± 21.7K     1.47M  … 1.55M           2 (10%)        ⚡- 11.6% ±  1.3%


$ poop "./zig-out/bin/asymmetric smp" "./zig-out/bin/asymmetric vroom" "./zig-out/bin/asymmetric mimalloc"
Benchmark 1 (4 runs): ./zig-out/bin/asymmetric smp
  measurement          mean ± σ            min … max           outliers         delta
  wall_time          1.43s  ± 2.55ms    1.42s  … 1.43s           0 ( 0%)        0%
  peak_rss           92.0MB ± 64.9MB    41.1MB …  186MB          0 ( 0%)        0%
  cpu_cycles         4.22G  ± 35.1M     4.17G  … 4.26G           0 ( 0%)        0%
  instructions       11.6G  ± 13.1M     11.6G  … 11.6G           0 ( 0%)        0%
  cache_references   81.5M  ± 1.92M     80.1M  … 84.1M           0 ( 0%)        0%
  cache_misses       18.7M  ±  845K     17.5M  … 19.3M           1 (25%)        0%
  branch_misses      3.85M  ± 81.1K     3.76M  … 3.92M           0 ( 0%)        0%
Benchmark 2 (4 runs): ./zig-out/bin/asymmetric vroom
  measurement          mean ± σ            min … max           outliers         delta
  wall_time          1.35s  ± 7.84ms    1.34s  … 1.35s           0 ( 0%)        ⚡-  5.7% ±  0.7%
  peak_rss           9.85MB ± 15.5KB    9.83MB … 9.87MB          0 ( 0%)        ⚡- 89.3% ± 86.3%
  cpu_cycles         4.29G  ± 90.4M     4.16G  … 4.36G           1 (25%)          +  1.7% ±  2.8%
  instructions       12.1G  ± 1.90M     12.1G  … 12.1G           0 ( 0%)        💩+  4.2% ±  0.1%
  cache_references   98.9M  ± 1.88M     96.9M  …  101M           0 ( 0%)        💩+ 21.4% ±  4.0%
  cache_misses       23.9M  ±  493K     23.3M  … 24.3M           0 ( 0%)        💩+ 27.8% ±  6.4%
  branch_misses      4.28M  ± 98.3K     4.14M  … 4.37M           1 (25%)        💩+ 11.3% ±  4.1%
Benchmark 3 (3 runs): ./zig-out/bin/asymmetric mimalloc
  measurement          mean ± σ            min … max           outliers         delta
  wall_time          1.84s  ± 64.3ms    1.77s  … 1.89s           0 ( 0%)        💩+ 28.6% ±  5.6%
  peak_rss           9.73MB ±    0      9.73MB … 9.73MB          0 ( 0%)          - 89.4% ± 107.3%
  cpu_cycles         5.57G  ±  241M     5.30G  … 5.77G           0 ( 0%)        💩+ 32.1% ±  7.2%
  instructions       12.6G  ± 28.7M     12.6G  … 12.7G           0 ( 0%)        💩+  8.7% ±  0.4%
  cache_references    177M  ± 11.7M      164M  …  186M           0 ( 0%)        💩+117.0% ± 18.2%
  cache_misses       31.4M  ± 2.56M     28.5M  … 33.4M           0 ( 0%)        💩+ 67.4% ± 18.3%
  branch_misses      7.81M  ±  833K     6.86M  … 8.42M           0 ( 0%)        💩+103.1% ± 27.1%
```

Note that the `mimalloc` run here is unfair, as it has to go through a shared library and does not benefit from all the
inlining vroom can get.

As can be observed, compared to `std.heap.SmpAllocator`, vroom is faster on the symmetric case, and exhibits better behavior on asymmetric workloads,
whereas `SmpAllocator` will let memory get stranded indefinitely on asymmetric workloads(!!).

Allocators are pretty hard to benchmark properly, so take these results with a grain of salt.
I would recommend comparing on your own workload before choosing vroom blindly.

## Tradeoffs

This library requires the user to manage their thread's allocator lifetime explicitly:

```zig
thread_local var heap: vroom.GeneralPurposeAllocator.Heap = .init();

// ...
const allocator = heap.allocator();
// allocate memory
defer heap.deinit();
```

For compatibility with `std.mem.Allocator`, a heap stored in the TLS is provided by the library automagically, and needs to be deinitialized with
`vroom.GeneralPurposeAllocator.unregister()`.

However, its lifetime **cannot** be managed automatically, and therefore this might lead e.g worker threads from `std.Io` to leak memory!
A solution to this would be to register callbacks on thread exits, but I have [failed](https://codeberg.org/ziglang/zig/issues/36664)
to convince the Zig team to adopt such a mechanism, so vroom only suitable for workloads where you control the lifetime of threads.


Additionally, this will only work on 64-bit targets, and currently only Linux, Windows and macOS are supported.