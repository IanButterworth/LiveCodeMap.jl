# LiveCodeMap.jl

A live map of the code loaded in a Julia session. Every method has a fixed
place on the map, grouped by module, and lights up while it runs, coloured by
what Julia is doing: running code, type inference, LLVM, garbage collection,
package loading, or parsing and lowering. Methods ring as they are compiled,
with their inference and LLVM time.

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
  that thread.

The left column shows what is running and the right one what is compiling.
Either folds to a strip: click its empty space, and click the strip to open
it again. The compile column folds itself while nothing has
been compiled for 10 seconds, and a folded one lights up while compiling.
Hold stops the fading and averages since you pressed it; pause freezes the map.

## Running the server yourself

```
julia -m LiveCodeMap [--record FILE | --replay FILE] [--agent-port 7878] [--http-port 7879]
```

A server started this way outlives the sessions it watches, so several runs
can be watched in turn. `--record` appends the stream as JSON lines;
`--replay` plays a recording back at its recorded pace. `LiveCodeMap.start()`
uses a server that is already listening.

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
