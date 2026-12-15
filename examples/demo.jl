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
using SparseArrays, Statistics, Dates, Printf, Test, Distributed, Serialization, TOML, Markdown, InteractiveUtils

sorting() = sort!(rand(10^5))
strings() = join(string.(rand(Int, 10^4), base=16), ",")
dicts() = (d = Dict{String,Int}(); for i in 1:10^5; d[string(i)] = i; end)
# each call sees a new mixed tuple type, so `crunch` keeps being inferred and compiled
compiling() = crunch(Tuple(rand((1, 1.0, Int8(1), UInt16(1), 1f0), rand(5:20))))
linalg() = (A = rand(200, 200); A \ rand(200))
parsing() = Meta.parse(repeat("(a + b * c) - ", 2000) * "1")

for round in 1:3
    phase("sorting", sorting, 4)
    phase("strings", strings, 4)
    phase("dicts", dicts, 4)
    phase("compiling", compiling, 4)
    phase("linear algebra", linalg, 4)
    phase("parsing", parsing, 4)
end
LiveCodeMap.stop()
