# A workload that moves between phases, so the map shows heat moving around.
#     julia --project -t auto,2 examples/demo.jl
using LiveCodeMap, LinearAlgebra
LiveCodeMap.start(open = get(ENV, "LIVECODEMAP_OPEN", "1") == "1")

crunch(x) = sum(x .* 2) + prod(reverse(x))

function phase(name, f, secs)
    println(name); flush(stdout)
    t = time()
    while time() - t < secs
        f()
    end
end

println("loading packages"); flush(stdout)
@eval using SparseArrays, Statistics, Dates, Printf, Test, Distributed, Serialization, TOML, Markdown, InteractiveUtils

for round in 1:3
    phase("sorting", () -> sort!(rand(10^5)), 4)
    phase("strings", () -> join(string.(rand(Int, 10^4), base=16), ","), 4)
    phase("dicts", () -> (d = Dict{String,Int}(); for i in 1:10^5; d[string(i)] = i; end), 4)
    # each call sees a new mixed tuple type, so `crunch` keeps being inferred and compiled
    phase("compiling", () -> crunch(Tuple(rand((1, 1.0, Int8(1), UInt16(1), 1f0), rand(5:20)))), 4)
    phase("linear algebra", () -> (A = rand(200, 200); A \ rand(200)), 4)
    phase("parsing", () -> Meta.parse(repeat("(a + b * c) - ", 2000) * "1"), 4)
end
LiveCodeMap.stop()
