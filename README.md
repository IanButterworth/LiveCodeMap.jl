# LiveCodeMap.jl

A live map of the code loaded in a Julia session. Every method has a fixed
place on the map, grouped by module, and lights up while it runs, coloured by
what Julia is doing: running code, type inference, LLVM, garbage collection,
package loading, or parsing and lowering. Methods ring as they are compiled,
with their inference and LLVM time.

![LiveCodeMap running examples/demo.jl: heat moves from sorting to strings, dicts, a burst of compilation and then BLAS](docs/demo.gif)

*[`examples/demo.jl`](examples/demo.jl) on Julia 1.13.5. The same recording
at full resolution: [docs/demo.mp4](docs/demo.mp4).*

```julia
# julia -t auto,2
using LiveCodeMap
LiveCodeMap.start(open = true)
```

`start` launches a small server in a separate Julia process and prints the
address to open (`http://127.0.0.1:7879`). Stop with `LiveCodeMap.stop()`.

Julia needs an interactive thread besides the one calling `start` (hence
`-t auto,2`), because the agent runs there and must not compete with the code
it watches. LiveCodeMap takes over the sampling profiler, so don't use `@profile`
while it runs. Julia 1.12 or later.

## What it shows

| | |
|:-:|:-:|
| ![Overview during a burst of compilation](docs/overview.png) | ![A compile trigger hovered](docs/triggers.png) |
| While `crunch` is compiled for new argument types: rings mark compiled methods, and the right column lists them with their inference and LLVM time. | Hovering a compile trigger draws lines from the calling code to everything it caused to be compiled. |
| ![Zoomed in on sort.jl, with a tooltip](docs/zoom.png) | |
| Zoomed in on `sort.jl` while sorting. Faint lines mark file boundaries; the tooltip shows the method's share of a thread. | |


- **The map.** Each module gets runs of a space-filling curve in load order,
  with room to grow, so methods keep their place as code loads and you learn
  where things live. Native code (the runtime, LLVM, BLAS, system libraries)
  is grouped by library. Brightness is the share of one thread's time spent in
  the method over the last half-life (the "linger" slider); lines are calls.
- **Doing now.** Time by category for the main thread, or all threads.
- **Hottest stack.** The most common whole stack recently, as sampled.
- **Compiled.** Methods compiled in the last 10 seconds, by inference and LLVM
  time, with how many specializations. LLVM time is reported for code that got
  its own native code; inlined code has inference time only.
- **Compile triggers.** The call that made Julia infer and compile, for
  example a function calling another with argument types it hasn't seen,
  with everything compiled because of it. Hover one to draw lines on the map
  from the caller to what it caused to be compiled; the tooltip has the
  calling stack. Hovering a compiled method shows its triggers the same way.
- **Timeline.** A minute of thread time by category, with the reported compile
  time as a white line, and one lane per thread. Click a lane to show only
  that thread. In between is the live heap, with a green mark for each tick that
  collected garbage, taller for longer, and white for a full collection.
- **Memory.** Under the categories: the live heap, the process's memory, how fast
  code is allocating, and the share of the last second spent paused for
  collections. The counts cover the whole process, and the agent itself
  allocates about 0.2 MiB/s.
- **Threads.** A tag marks the method each thread has spent the most time in over
  the last fraction of a second, in the colour of what it is doing. GC threads
  have none.

The left column shows what is running and the right one what is compiling.
Either folds to a strip: click its empty space, and click the strip to open
it again. The compile column folds itself while nothing has
been compiled for 10 seconds, and a folded one lights up while compiling.
Hold stops the fading and averages since you pressed it; pause freezes the map.

## The 3D view

Switch to it with the 3D button, or open `http://127.0.0.1:7879/#3d`. The map
becomes the ground, with every method in the same place, and methods rise into
towers while they run: height and brightness are the share of a thread's time,
on a log scale. Calls arc overhead with pulses running from caller to callee,
and a method sends up a ring and a beam when it is compiled.

- Drag to look around, shift-drag or right-drag to pan, scroll to zoom.
- W, A, S, D or the arrow keys fly, Q and E turn, R and F move away and closer.
- Double-click a method to go to it, or empty space to see the whole map again.
  Clicking a method in the side lists also takes you there.
- Follow keeps the camera on the hottest method, or on the pinned one.
- Full screen hides everything but the map. It works for the flat map too.

It needs a browser with WebGL 2.

## Running the server yourself

```
julia -m LiveCodeMap [--record FILE | --replay FILE] [--agent-port 7878] [--http-port 7879]
```

A server started this way outlives the sessions it watches, so several runs
can be watched in turn. `--record` appends the stream as JSON lines;
`--replay` plays a recording back at its recorded pace. `LiveCodeMap.start()`
uses a server that is already listening. The server shows one session at a
time: while one is connected, `start` in another session fails with an error
rather than waiting.

To watch a script from its first line, put `using LiveCodeMap; LiveCodeMap.start()`
at the top of it. `examples/demo.jl` runs a workload that moves between
sorting, strings, dictionaries, compiling, linear algebra and parsing.

## How it works

- The agent keeps the sampling profiler running (every 1 ms by default) and
  drains its buffer every 50 ms on its own interactive thread. It maps each
  sampled address to a method: native code by the dynamic linker's symbol
  table, JIT code by the JIT's own table, and only system and package image
  code by debug info.
- Compile events come from the list of newly inferred code that the runtime
  keeps for precompilation. The agent swaps in a fresh list each tick and reads
  the inference and LLVM times recorded on each `CodeInstance`.
- Triggers come from the backtraces the runtime can record each time dispatch
  enters inference. Code inferred during that entrance is tied to it by
  following the edges of the code it asked for, which stays right when several
  threads compile at once. When inference enters itself again from inside the
  compiler, the outer entrance counts as the trigger.
- The agent sleeps and writes with plain system calls rather than libuv, so a
  busy main thread can't stall it.
- The server and browser do the layout, fading and drawing.

## Overhead

A single-threaded workload (sorting, string building, `Dict` inserts) timed
with LiveCodeMap off and on, at its default 1 ms sampling delay, under
`-t auto,2`. "Samples/s" counts the stack samples the server received from
threads that were awake, which here is mostly the one busy thread.

| Julia | Threads | Off | On | Slowdown | Samples/s |
|:--|--:|--:|--:|--:|--:|
| 1.12.7 * | 15+2 | 3.19 s | 3.30 s | +3.3% | 847 |
| 1.13.5 | 15+2 | 2.76 s | 2.85 s | +3.2% | 759 |
| 1.14.0-beta2 | 15+2 | 2.15 s | 2.21 s | +3.0% | 708 |
| master ([`d1be4fe`](https://github.com/JuliaLang/julia/commit/d1be4fee10)) | 15+2 | 2.20 s | 2.24 s | +2.1% | 724 |
| master + framehop ([JuliaLang/julia#62395](https://github.com/JuliaLang/julia/pull/62395)) | 15+2 | 2.19 s | 2.22 s | +1.4% | 728 |

Medians of 8 runs per build: each build ran twice, in the order 1.13, 1.14,
master, framehop, then back, each time off, on, on, off, twice in a fresh
process. Apple M5 Pro, macOS 27.2. The off times vary by about 3% between
runs, so the slowdowns above are all within noise of each other, framehop
included.

\* 1.12 starts fewer threads for `-t auto,2`, so it was rerun later with
`-t 15,2`, in the order 1.12, 1.13, 1.13, 1.12. In that run 1.13 came out at
+1.1% and 812 samples/s, against +3.2% and 759 above, which shows how much
these numbers move from one run to the next.

On macOS the sampler samples every thread in turn, then waits the 1 ms
delay, so each round takes about 1.4 to 1.6 ms with 17 threads and every
thread is sampled roughly 650 to 750 times a second. The faster stack
unwinding in the framehop PR makes no measurable difference to that rate or
to LiveCodeMap's overhead here.

## Limits

- Categories come from frame names, libraries and modules, so they are
  heuristics.
- From Julia 1.14 the JIT compiles code in batches and records the batch's
  LLVM time on each method in it. LiveCodeMap shares that time out over the
  batch, so per-method LLVM times are estimates there.
- Peak memory is about 200 MiB higher with the agent running, from the
  method-to-node tables, debug-info lookups and the agent's own code.
- Julia releases have no way to take the profile buffer while the sampler
  writes to it, so the agent reads it from behind a cursor and a rare sample
  can be garbage. A Julia build with `jl_profile_take_data` (not yet upstream)
  takes it under the sampler's lock; `start` reports which is in use.
- Not tested on Windows.
