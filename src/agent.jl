# The agent runs inside the Julia process being watched. It keeps the sampling
# profiler running, drains its buffer every `interval` seconds, turns each
# sample into the methods on its stack, and sends per-tick counts, plus the
# methods compiled since the last tick, to the server as JSON lines over TCP.
# Layout, decay and drawing happen in the browser.

const KIND_JULIA, KIND_NATIVE, KIND_TOPLEVEL = 0, 1, 2

# What a sample is doing. Each node may have a category; the innermost node on
# the stack that has one decides, so inference called from a `jl_compile*`
# frame counts as inference, and code with no category (user code, Base
# helpers) takes the category of its nearest caller that has one.
const CAT_NONE, CAT_RUN, CAT_INFER, CAT_CODEGEN, CAT_GC, CAT_LOAD, CAT_LOWER, CAT_WAIT =
    Int8(-1), Int8(0), Int8(1), Int8(2), Int8(3), Int8(4), Int8(5), Int8(6)

const GC_FUNCS = r"gc_collect|^_*i?jl_gc_mark|^_*gc_mark|^_*gc_sweep|^_*i?jl_gc_sweep|gc_drain|ws_queue_steal|gc_scrub|jl_gc_wait_for_the_world|gc_parallel|gc_should_mark|gc_page_"
const LOAD_FUNCS = r"^_*i?jl_(restore|insert_backedges|verify_|init_restored|activate_methods)|staticdata|jl_load_dynamic_library|^_*i?jl_dlopen|^_*dlopen"
const LOWER_FUNCS = r"^_*i?jl_(lower|parse|expand|fl_)|^_*fl_"
# The innermost frame of a blocked thread (lock waits, sleeps, I/O waits).
const IDLE_FUNCS = r"^_*(psynch_cvwait|psynch_mutexwait|psynch_rw_wrlock|psynch_rw_rdlock|ulock_wait2?|semwait_signal|mach_msg2?_trap|mach_msg|select|kevent|workq_kernreturn|pthread_cond_wait|pthread_cond_timedwait|nanosleep|usleep|wait4|epoll_wait|epoll_pwait|futex|syscall|sem_wait|lll_lock_wait|poll|uv__io_poll)$"
# Package loading in Base. Not all of loading.jl: `include` lives there too and runs scripts.
const LOAD_METHODS = r"^_*(require|_require|include_from_serialized|tryrequire|require_search|locate_package|load_path|find_package|identify_package|run_package_callbacks|run_extension_callbacks|insert_extension_triggers|register_restored_modules|stale_cachefile|isprecompiled|concrete_dependencies)"
# JuliaLowering files that drive evaluation (and so run user code) rather than lower it.
const LOWERING_DRIVERS = ("eval.jl", "hooks.jl", "runtime.jl")

struct DlInfo
    fname::Cstring
    fbase::Ptr{Cvoid}
    sname::Cstring
    saddr::Ptr{Cvoid}
end

mutable struct State
    sock::Union{Nothing,TCPSocket}
    task::Union{Nothing,Task}
    running::Bool
    interval::Float64
    delay::Float64
    take::Ptr{Cvoid}                     # jl_profile_take_data, if the runtime has it
    cursor::Int                          # buffer words already consumed, without take
    gdblookupci::Ptr{Cvoid}
    workers::Set{Int32}                  # Julia threads; the rest are GC threads
    node_ids::IdDict{Any,Int32}          # Method => node id
    native_ids::Dict{Tuple{String,String},Int32}
    nodes::Vector{Any}                   # all nodes, as tuples, for (re)sending
    nsent::Int
    cat::Vector{Int8}                    # per node
    kind::Vector{Int8}                   # per node
    idle::Set{Int32}
    ip_nodes::Dict{UInt,Vector{Int32}}   # ip => node ids, innermost first
    world::UInt
    lastscan::Float64
    loadrank::IdDict{Module,Int}
    # per-tick scratch, emptied but kept between ticks
    buf::Vector{UInt}
    stack::Vector{Int32}
    seen::Set{Int32}
    selfc::Dict{NTuple{3,Int32},Int32}   # (node, thread, category) => count
    inclc::Dict{NTuple{3,Int32},Int32}
    edges::Dict{Tuple{Int32,Int32},Int32}
    path::Vector{Int32}
    leaves::Dict{NTuple{3,Int32},Int32}  # (call path, thread, category) => count
    # Call paths, as a tree that is sent once and then counted by number.
    tree::Dict{Tuple{Int32,Int32},Int32} # (path of the caller or 0, node) => path
    newpaths::Vector{Int32}              # caller, node, caller, node, ... not sent yet
end
State() = State(nothing, nothing, false, 0.05, 0.001, C_NULL, 0, C_NULL, Set{Int32}(),
    IdDict{Any,Int32}(), Dict{Tuple{String,String},Int32}(), Any[], 0, Int8[], Int8[], Set{Int32}(),
    Dict{UInt,Vector{Int32}}(), UInt(0), 0.0, IdDict{Module,Int}(), UInt[], Int32[], Set{Int32}(),
    Dict{NTuple{3,Int32},Int32}(), Dict{NTuple{3,Int32},Int32}(), Dict{Tuple{Int32,Int32},Int32}(),
    Int32[], Dict{NTuple{3,Int32},Int32}(), Dict{Tuple{Int32,Int32},Int32}(), Int32[])

const S = State()

jsonstr(io, s) = (print(io, '"'); escape_string(io, String(s), "\""); print(io, '"'))

function newnode!(cat, kind, top, mod, file, line, name)
    push!(S.cat, cat)
    push!(S.kind, kind)
    id = Int32(length(S.cat))
    push!(S.nodes, (id, kind, top, mod, file, line, name))
    return id
end

# The compiler and the parser/lowering get their own regions rather than
# being part of Core or Base.
function topmodule(mod::Module)
    m = mod
    while true
        nameof(m) in (:Compiler, :JuliaSyntax, :JuliaLowering) && return m
        p = parentmodule(m)
        p === m && return Base.moduleroot(mod)
        m = p
    end
end

# Stdlib methods record the path they were built at, often on a CI machine.
function displayfile(file::String)
    f = try
        Base.fixup_stdlib_path(file)
    catch
        file
    end
    startswith(f, Sys.STDLIB * "/") && return "@stdlib" * f[length(Sys.STDLIB)+1:end]
    # Some Base files, such as JuliaSyntax's, keep the path of the machine that built Julia.
    # Show them relative to base/, like other Base files, if the local copy is there.
    if isabspath(f) && !isfile(f)
        i = findlast("/base/", f)
        if i !== nothing
            rel = f[last(i)+1:end]
            isfile(joinpath(BASEDIR, rel)) && return rel
        end
    end
    return Base.contractuser(f)
end
const BASEDIR = joinpath(Sys.BINDIR, Base.DATAROOTDIR, "julia", "base")

function method_node(m::Method)
    id = get(S.node_ids, m, Int32(0))
    id != 0 && return id
    top = topmodule(m.module)
    tn = nameof(top)
    file = displayfile(string(m.file))
    cat = tn === :Compiler ? CAT_INFER :
          tn in (:JuliaSyntax, :JuliaLowering) ? (any(f -> endswith(file, f), LOWERING_DRIVERS) ? CAT_NONE : CAT_LOWER) :
          startswith(string(m.module), "Base.Precompilation") ? CAT_LOAD :
          (top === Base && (endswith(file, "staticdata.jl") ||
              (endswith(file, "loading.jl") && occursin(LOAD_METHODS, string(m.name))))) ? CAT_LOAD : CAT_NONE
    id = newnode!(cat, KIND_JULIA, string(top), string(m.module), file, m.line, string(m.name))
    S.node_ids[m] = id
    return id
end

function demangle(s::String)
    startswith(s, "_Z") || return s
    st = Ref{Cint}(0)
    p = ccall(:__cxa_demangle, Ptr{UInt8}, (Cstring, Ptr{Cvoid}, Ptr{Cvoid}, Ref{Cint}), s, C_NULL, C_NULL, st)
    p == C_NULL && return s
    d = unsafe_string(p)
    Libc.free(p)
    return d
end

function libregion(lib::String)
    startswith(lib, "libLLVM") && return "native: LLVM"
    startswith(lib, "libjulia-codegen") && return "native: codegen"
    startswith(lib, "libjulia-internal") && return "native: runtime"
    (startswith(lib, "libopenblas") || startswith(lib, "libblastrampoline")) && return "native: BLAS"
    (startswith(lib, "libsystem") || startswith(lib, "libc.") || startswith(lib, "libc-") ||
     startswith(lib, "libpthread") || startswith(lib, "libdyld") || lib == "dyld" || startswith(lib, "ld-linux")) && return "native: system"
    return "native: " * replace(lib, r"(\.\d+)*\.(dylib|so)(\.\d+)*$" => "")
end

# Native frames have no Method. They are grouped by library, using the
# dynamic linker's symbol table rather than debug info.
function native_node(lib::String, func::String)
    key = (lib, func)
    id = get(S.native_ids, key, Int32(0))
    id != 0 && return id
    top = libregion(lib)
    cat = top in ("native: LLVM", "native: codegen") ? CAT_CODEGEN :
          occursin(IDLE_FUNCS, func) ? CAT_WAIT :
          occursin(GC_FUNCS, func) ? CAT_GC :
          occursin(LOAD_FUNCS, func) ? CAT_LOAD :
          occursin(LOWER_FUNCS, func) ? CAT_LOWER : CAT_NONE
    id = newnode!(cat, KIND_NATIVE, top, top, lib, 0, demangle(func))
    S.native_ids[key] = id
    cat == CAT_WAIT && push!(S.idle, id)
    return id
end

function toplevel_node(file::String)
    key = ("toplevel", file)
    id = get(S.native_ids, key, Int32(0))
    id != 0 && return id
    id = newnode!(CAT_NONE, KIND_TOPLEVEL, "toplevel", "toplevel", displayfile(file), 0, "top-level scope")
    S.native_ids[key] = id
    return id
end

function linfo_node(@nospecialize(li))
    if li isa Core.CodeInstance
        li = li.def
        li isa Core.ABIOverride && (li = li.def)
    end
    li isa Core.MethodInstance && (li = li.def)
    li isa Method && return method_node(li)
    return Int32(0)
end

function frame_node(fr::StackFrame)
    id = linfo_node(fr.linfo)
    id != 0 && return id
    (fr.linfo isa Core.CodeInfo || fr.func === Symbol("top-level scope")) && return toplevel_node(string(fr.file))
    return Int32(0)
end

isimage(path::String) = endswith(path, "sys.dylib") || endswith(path, "sys.so") || occursin("/compiled/v", path)

# Map an ip to the nodes it stands for, innermost first. Native code uses
# dladdr and JIT code the JIT's own table; only code in a system or package
# image needs a debug-info lookup (which also gives the inlined frames).
function ip_nodes(ip::UInt)
    v = get(S.ip_nodes, ip, nothing)
    v === nothing || return v
    v = Int32[]
    info = Ref{DlInfo}()
    p = Ptr{Cvoid}(ip)
    if ccall(:dladdr, Cint, (Ptr{Cvoid}, Ref{DlInfo}), p, info) != 0 && info[].fname != C_NULL
        path = unsafe_string(info[].fname)
        if isimage(path)
            for fr in StackTraces.lookup(p)
                id = frame_node(fr)
                id == 0 || push!(v, id)
            end
        else
            sname = info[].sname == C_NULL ? "?" : unsafe_string(info[].sname)
            push!(v, native_node(basename(path), sname))
        end
    elseif S.gdblookupci != C_NULL
        ci = ccall(S.gdblookupci, Ptr{Cvoid}, (Ptr{Cvoid},), p)
        if ci != C_NULL
            id = linfo_node(unsafe_pointer_to_objref(ci))
            id == 0 || push!(v, id)
        end
    else
        # Before 1.14 the JIT can't be asked directly, so use its debug info.
        for fr in StackTraces.lookup(p)
            id = frame_node(fr)
            id == 0 || push!(v, id)
        end
    end
    S.ip_nodes[ip] = v
    return v
end

function loadrank(top::Module)
    get!(S.loadrank, top) do
        top === Core ? 0 : top === Base ? 1 : top === Main ? 3 :
        nameof(top) === :Compiler ? 2 :
        something(findfirst(x -> x === top, Base.loaded_modules_order), 10_000) + 10
    end
end

# Register every method in the method table, so the map shows all loaded code,
# not just code that has been sampled. New methods are sent ordered by module
# load order, then file and line, so the browser can lay them out in order.
function scan_methods!()
    w = Base.get_world_counter()
    w == S.world && return
    S.world = w
    S.lastscan = time()
    fresh = Method[]
    Base.visit(Core.methodtable) do m
        haskey(S.node_ids, m) || push!(fresh, m)
    end
    keys = [(loadrank(topmodule(m.module)), nameof(m.module), m.file, m.line) for m in fresh]
    foreach(i -> method_node(fresh[i]), sortperm(keys))
    return
end

const META = Profile.nmeta + 1   # metadata words plus the trailing NULL
# The tree of call paths starts again when it gets this big, which bounds memory
# here, in the server and in the browser.
const MAXPATHS = 100_000

# Number the call path of the sample in `S.path`, which is innermost first.
function callpath!()
    at = Int32(0)
    for k in length(S.path):-1:1
        key = (at, S.path[k])
        at = get(S.tree, key, Int32(0))
        if at == 0
            push!(S.newpaths, key[1], key[2])
            at = S.tree[key] = Int32(length(S.tree) + 1)
        end
    end
    return at
end

# Count the complete sample blocks in data[1:n]. Returns the number of samples
# kept and the index of the last block end, so a partial block is read next time.
# Sampling rounds seen, counted on the agent's own thread, which every round
# samples once. A round is the delay plus the time to sample every thread, so
# this is the real number of samples a thread can have had.
const ROUNDS = Ref(0)
const ROUND_TID = Ref{UInt}(0)

function process!(data::Vector{UInt}, n::Int, skip_task::UInt)
    nsamples = 0
    start = 1
    for i in 1:n
        Profile.is_block_end(data, i) || continue
        stop = i - META - 1        # last ip of this block
        tid = Int32(data[i - Profile.META_OFFSET_THREADID] % Int32)
        taskid = data[i - Profile.META_OFFSET_TASKID]
        sleeping = data[i - Profile.META_OFFSET_SLEEPSTATE] == 2
        bstart = start
        start = i + 1
        data[i - Profile.META_OFFSET_THREADID] == ROUND_TID[] && (ROUNDS[] += 1)
        (sleeping || taskid == skip_task) && continue
        stack = S.stack
        empty!(stack)
        for j in bstart:stop
            append!(stack, ip_nodes(data[j]))
        end
        isempty(stack) && continue
        # A blocked GC thread is idle; a blocked Julia thread is waiting.
        stack[1] in S.idle && !(tid in S.workers) && continue
        nsamples += 1
        cat = CAT_RUN
        for id in stack
            c = S.cat[id]
            if c != CAT_NONE
                cat = c
                break
            end
        end
        selfkey = (stack[1], tid, Int32(cat))
        S.selfc[selfkey] = get(S.selfc, selfkey, Int32(0)) + Int32(1)
        empty!(S.seen)
        empty!(S.path)
        for k in eachindex(stack)
            id = stack[k]
            if !(id in S.seen)
                push!(S.seen, id)
                key = (id, tid, Int32(cat))
                S.inclc[key] = get(S.inclc, key, Int32(0)) + Int32(1)
                # A call path has each method once, at its innermost call, so recursion
                # can't make endless paths. Native frames between Julia methods are left
                # out, and so is the inside of the compiler.
                if k == 1 || S.kind[id] != KIND_NATIVE
                    if length(S.path) > 1 && S.cat[id] == CAT_INFER && S.cat[S.path[end]] == CAT_INFER
                        S.path[end] = id
                    else
                        push!(S.path, id)
                    end
                end
            end
            if k < length(stack)
                caller = stack[k+1]
                caller == id && continue
                e = (caller, id)
                S.edges[e] = get(S.edges, e, Int32(0)) + Int32(1)
            end
        end
        leaf = (callpath!(), tid, Int32(cat))
        S.leaves[leaf] = get(S.leaves, leaf, Int32(0)) + Int32(1)
    end
    return nsamples, start - 1
end

function writecounts(io, d::Dict{NTuple{3,Int32},Int32})
    first = true
    for ((a, b, c), v) in d
        first || print(io, ',')
        print(io, a, ',', b, ',', c, ',', v)
        first = false
    end
end

# Take everything sampled since the last tick. With jl_profile_take_data the
# runtime copies and empties the buffer under the sampler's lock. Without it,
# read from a cursor while the sampler appends: only complete blocks are
# counted, but without a barrier a rare sample can be garbage.
function drain!(skip_task::UInt)
    if S.take != C_NULL
        while true
            n = GC.@preserve S @ccall gc_safe=true $(S.take)(pointer(S.buf)::Ptr{UInt}, length(S.buf)::Csize_t)::Csize_t
            n <= length(S.buf) && return first(process!(S.buf, Int(n), skip_task))
            resize!(S.buf, 2n)
        end
    end
    readbuf() = (n = Profile.len_data() - S.cursor;
                 n > 0 && (length(S.buf) < n && resize!(S.buf, n);
                           GC.@preserve S unsafe_copyto!(pointer(S.buf), Profile.get_data_pointer() + S.cursor * sizeof(UInt), n));
                 max(n, 0))
    nsamples, used = process!(S.buf, readbuf(), skip_task)
    S.cursor += used
    if S.cursor > Profile.maxlen_data() ÷ 2
        # On macOS, starting the timer again before the last alarm has fired
        # starts a second alarm chain, so wait a few periods first.
        Profile.stop_timer()
        gcsafe_sleep(max(3 * S.delay, 0.002))
        nsamples += first(process!(S.buf, readbuf(), skip_task))
        Profile.clear()
        S.cursor = 0
        Profile.start_timer()
    end
    return nsamples
end

# Compile events. The runtime appends every newly inferred CodeInstance to the
# array set with jl_set_newly_inferred (precompilation uses the same list), and,
# each time dispatch enters inference, the CodeInstance it asked for and a
# backtrace to the array set with jl_set_inference_entrance_backtraces.
# Swapping in fresh arrays takes the runtime's locks, so no event is lost or
# seen twice. Inference time is known at once; LLVM time is filled in when the
# code is compiled, often later and only for code that is not inlined.
mutable struct Compiles
    on::Bool
    inferred::Vector{Any}
    entrances::Vector{Any}                       # CodeInstance, backtrace, CodeInstance, ...
    # Spare lists, swapped in each tick. They keep their room, so the runtime
    # rarely has to grow the list it appends to (on 1.12 to 1.14 growing it
    # while recording a backtrace is unsafe).
    spare_inferred::Vector{Any}
    spare_entrances::Vector{Any}
    # Newly inferred code waits here until an entrance claims it, by reaching
    # it through the edges of the code it asked for.
    waiting::IdDict{Any,Float64}                 # CodeInstance => time seen
    trigger_of::IdDict{Any,Int32}                # CodeInstance => trigger
    pending::Vector{Tuple{Core.CodeInstance,Int32,Float64}}  # waiting for LLVM: (ci, node, time inferred)
    # per tick
    bynode::Dict{Int32,NTuple{3,Float64}}        # node => (specializations, inference s, LLVM s)
    bytrigger::Dict{Int32,Tuple{Int,Int,Float64,Float64,Set{Int32}}}  # trigger => (entrances, specializations, inference s, LLVM s, nodes)
    # triggers, numbered from 1 by the stack that led to them
    trigger_ids::Dict{Tuple{Vector{Int32},String},Int32}
    triggers::Vector{Tuple{Vector{Int32},String}}  # (stack innermost first, location of top-level code or "")
    nsent::Int
end
Compiles() = Compiles(false, Any[], Any[], Any[], Any[], IdDict{Any,Float64}(), IdDict{Any,Int32}(),
    Tuple{Core.CodeInstance,Int32,Float64}[], Dict{Int32,NTuple{3,Float64}}(),
    Dict{Int32,Tuple{Int,Int,Float64,Float64,Set{Int32}}}(), Dict{Tuple{Vector{Int32},String},Int32}(),
    Tuple{Vector{Int32},String}[], 0)
const CM = Compiles()

const MAXPENDING = 50_000
const LISTROOM = 1 << 15
# How long inferred code waits for an entrance to claim it, and for its LLVM
# time. Long first calls can infer for many seconds before their entrance is
# recorded, so this is generous.
const EXPIRE = 120.0
const UNATTRIBUTED = Int32(0)    # inferred without an entrance claiming it, e.g. by `precompile`
const OWN = Int32(-1)            # the agent's own compiles, left out
# From 1.14 the JIT compiles code in batches and gives each CodeInstance the
# whole batch's time, so the time is shared out over the batch.
const BATCHED_JIT = VERSION >= v"1.14-"
halftime(x::UInt16) = Float64(reinterpret(Float16, x))

function set_compile_lists(inferred, entrances)
    ccall(:jl_set_inference_entrance_backtraces, Cvoid, (Any,), entrances)
    ccall(:jl_set_newly_inferred, Cvoid, (Any,), inferred)
end

function addcompile!(id::Int32, n, infer, codegen)
    c = get(CM.bynode, id, (0.0, 0.0, 0.0))
    CM.bynode[id] = (c[1] + n, c[2] + infer, c[3] + codegen)
end

function addtrigger!(k::Int32, nentr, nspec, infer, codegen, node)
    k == OWN && return
    t = get!(() -> (0, 0, 0.0, 0.0, Set{Int32}()), CM.bytrigger, k)
    node == 0 || push!(t[5], node)
    CM.bytrigger[k] = (t[1] + nentr, t[2] + nspec, t[3] + infer, t[4] + codegen, t[5])
end

nodetop(id) = S.nodes[id][3]

# The frames that called into inference, innermost first, from the innermost
# Julia frame. Returns nothing when that frame is in the compiler: inference
# entered again from inside itself, and the outer entrance is the trigger.
function trigger!(ci::Core.CodeInstance, bt)
    m = ci.def
    m isa Core.ABIOverride && (m = m.def)
    m isa Core.MethodInstance && m.def isa Method && m.def.module === (@__MODULE__) && return OWN
    stack = Int32[]
    for fr in Base._reformat_bt(bt[1], bt[2])
        ids = fr isa Ptr ? ip_nodes(UInt(fr)) : Int32[frame_node(f) for f in StackTraces.lookup(fr)]
        for id in ids
            (id == 0 || S.nodes[id][2] == KIND_NATIVE) && continue
            isempty(stack) && nodetop(id) == "Compiler" && return nothing
            nodetop(id) == "LiveCodeMap" && return OWN
            !isempty(stack) && stack[end] == id && continue
            push!(stack, id)
            length(stack) >= 12 && break
        end
        length(stack) >= 12 && break
    end
    where = ""
    mi = ci.def
    mi isa Core.ABIOverride && (mi = mi.def)
    if mi isa Core.MethodInstance && mi.def isa Module
        # Top-level code is compiled when it is evaluated, so it triggers itself.
        try
            file, line = Base.IRShow.debuginfo_firstline(ci.debuginfo)
            where = "$(basename(string(file))):$line"
            stack = Int32[toplevel_node(string(file))]
        catch
        end
    end
    key = (stack, where)
    get!(CM.trigger_ids, key) do
        push!(CM.triggers, key)
        Int32(length(CM.triggers))
    end
end

# Claim the newly inferred code reachable from `root` through its edges.
function claim!(root, k::Int32, bymi::IdDict{Any,Any})
    queue = Any[root]
    seen = Base.IdSet{Any}()
    while !isempty(queue)
        x = pop!(queue)
        x in seen && continue
        push!(seen, x)
        if haskey(CM.waiting, x)
            delete!(CM.waiting, x)
            CM.trigger_of[x] = k
            addtrigger!(k, 0, 1, halftime(x.time_infer_self), 0.0, linfo_node(x))
        end
        x isa Core.CodeInstance || continue
        edges = x.edges
        edges isa Core.SimpleVector || continue
        for e in edges
            y = e isa Core.CodeInstance ? e : e isa Core.MethodInstance ? get(bymi, e, nothing) : nothing
            y !== nothing && haskey(CM.waiting, y) && push!(queue, y)
        end
    end
end

function compiles!(now::Float64)
    # Entrances first: an entrance is recorded after its inference finishes,
    # so the code it inferred is in this batch or an earlier one.
    entrances, inferred = CM.entrances, CM.inferred
    CM.entrances, CM.inferred = CM.spare_entrances, CM.spare_inferred
    set_compile_lists(CM.inferred, CM.entrances)
    CM.spare_entrances, CM.spare_inferred = entrances, inferred
    for ci in inferred
        ci isa Core.CodeInstance || continue
        id = linfo_node(ci)
        (id == 0 || nodetop(id) == "LiveCodeMap") && continue
        addcompile!(id, 1, halftime(ci.time_infer_self), 0.0)
        CM.waiting[ci] = now
        length(CM.pending) < MAXPENDING && push!(CM.pending, (ci, id, now))
    end
    if !isempty(entrances)
        bymi = IdDict{Any,Any}()
        for ci in keys(CM.waiting)
            bymi[ci.def] = ci
        end
        for i in 1:2:length(entrances)-1
            ci = entrances[i]
            ci isa Core.CodeInstance || continue
            k = trigger!(ci, entrances[i+1])
            k === nothing && continue
            addtrigger!(k, 1, 0, 0.0, 0.0, 0)
            claim!(ci, k, bymi)
        end
    end
    expired = [ci for (ci, t) in CM.waiting if now - t > EXPIRE]
    for ci in expired
        delete!(CM.waiting, ci)
        CM.trigger_of[ci] = UNATTRIBUTED
        addtrigger!(UNATTRIBUTED, 0, 1, halftime(ci.time_infer_self), 0.0, linfo_node(ci))
    end
    empty!(entrances); empty!(inferred)
    llvm!(now)
end

function llvm!(now)
    done = Tuple{Core.CodeInstance,Int32,UInt16}[]
    filter!(CM.pending) do (ci, id, t)
        c = getfield(ci, :time_compile, :monotonic)
        c != 0 && (push!(done, (ci, id, c)); return false)
        if now - t > EXPIRE
            delete!(CM.trigger_of, ci)
            return false
        end
        return true
    end
    batch = Dict{UInt16,Int}()
    BATCHED_JIT && for (_, _, c) in done
        batch[c] = get(batch, c, 0) + 1
    end
    for (ci, id, c) in done
        t = halftime(c) / get(batch, c, 1)
        addcompile!(id, 0, 0.0, t)
        k = get(CM.trigger_of, ci, nothing)
        k === nothing || addtrigger!(k, 0, 0, 0.0, t, 0)
        delete!(CM.trigger_of, ci)
    end
end

function writecompiles(io)
    # per method: [node, specializations inferred, inference ms, LLVM ms]
    print(io, ",\"compiles\":[")
    first = true
    for (id, (n, inf, cg)) in CM.bynode
        first || print(io, ',')
        print(io, id, ',', Int(n), ',', round(1000inf; digits=2), ',', round(1000cg; digits=2))
        first = false
    end
    # triggers not sent before: [trigger, location, stack innermost first]
    print(io, "],\"newtriggers\":[")
    for i in CM.nsent+1:length(CM.triggers)
        stack, where = CM.triggers[i]
        i > CM.nsent + 1 && print(io, ',')
        print(io, '[', i, ','); jsonstr(io, where); print(io, ",["); join(io, stack, ','); print(io, "]]")
    end
    CM.nsent = length(CM.triggers)
    # per trigger: [trigger, entrances, specializations, inference ms, LLVM ms, [nodes compiled]]
    print(io, "],\"triggers\":[")
    first = true
    for (k, (ne, ns, inf, cg, ids)) in CM.bytrigger
        first || print(io, ',')
        print(io, '[', k, ',', ne, ',', ns, ',', round(1000inf; digits=2), ',', round(1000cg; digits=2), ",[")
        join(io, Iterators.take(ids, 40), ',')
        print(io, "]]")
        first = false
    end
    print(io, ']')
    empty!(CM.bynode); empty!(CM.bytrigger)
end

# Memory counters at the last tick, to report what changed since.
const GCNUM = Ref{Base.GC_Num}()

# [live heap bytes, then since the last tick: bytes allocated, collections, full
# collections, ms spent collecting; process memory in bytes]
function writememory(io)
    num = Base.gc_num()
    d = Base.GC_Diff(num, GCNUM[])
    GCNUM[] = num
    rss = Ref{Csize_t}(0)
    @ccall uv_resident_set_memory(rss::Ref{Csize_t})::Cint
    print(io, ",\"memory\":[", Base.gc_live_bytes(), ',', d.allocd, ',', d.pause, ',', d.full_sweep, ',',
          round(d.total_time / 1e6; digits=2), ',', Int(rss[]), ']')
end

function sendnodes(io)
    S.nsent == length(S.nodes) && return
    print(io, "{\"t\":\"nodes\",\"nodes\":[")
    for i in S.nsent+1:length(S.nodes)
        (id, kind, top, mod, file, line, name) = S.nodes[i]
        i > S.nsent + 1 && print(io, ',')
        print(io, '[', id, ',', kind, ',')
        jsonstr(io, top); print(io, ','); jsonstr(io, mod); print(io, ',')
        jsonstr(io, file); print(io, ',', line, ','); jsonstr(io, name); print(io, ']')
    end
    println(io, "]}")
    S.nsent = length(S.nodes)
end

# New call paths, numbered on from `base`: the number of the caller's path, or 0, and
# the node. A `base` of 1 starts a new tree.
function sendpaths(io)
    isempty(S.newpaths) && return
    print(io, "{\"t\":\"paths\",\"base\":", length(S.tree) - length(S.newpaths) ÷ 2 + 1, ",\"paths\":[")
    join(io, S.newpaths, ',')
    println(io, "]}")
    empty!(S.newpaths)
end

function tick!(io::IO, skip_task::UInt, dt::Float64)
    # Something else (a buffer-full stop, a user's `@profile`) may have stopped the timer.
    Profile.is_running() || Profile.start_timer()
    nsamples = drain!(skip_task)
    CM.on && compiles!(time())
    if Base.get_world_counter() != S.world && time() - S.lastscan > 1.0
        scan_methods!()
    end
    sendnodes(io)
    sendpaths(io)
    print(io, "{\"t\":\"tick\",\"dt\":", round(dt; digits=4), ",\"n\":", nsamples, ",\"rounds\":", ROUNDS[], ",\"self\":[")
    ROUNDS[] = 0
    writecounts(io, S.selfc)
    print(io, "],\"incl\":[")
    writecounts(io, S.inclc)
    print(io, "],\"edges\":[")
    first = true
    for ((a, b), c) in S.edges
        first || print(io, ',')
        print(io, a, ',', b, ',', c)
        first = false
    end
    # per call path: [path, thread, category, samples]
    print(io, "],\"leaves\":[")
    writecounts(io, S.leaves)
    print(io, ']')
    writememory(io)
    writecompiles(io)
    println(io, '}')
    empty!(S.selfc); empty!(S.inclc); empty!(S.edges); empty!(S.leaves)
    length(S.tree) > MAXPATHS && empty!(S.tree)
    return
end

# The agent runs on an interactive thread other than the caller's, so that
# the code being watched cannot starve it and it cannot hold up the default pool.
function agent_thread()
    me = Threads.threadid()
    ia = filter(!=(me), Threads.threadpooltids(:interactive))
    isempty(ia) && error("LiveCodeMap needs an interactive thread besides this one: start julia with `-t auto,2`")
    return last(ia)
end

# The loop sleeps and writes with plain system calls, not libuv. Timers and
# sockets in libuv only make progress on the thread running the event loop,
# usually the main thread, so code that keeps it busy would stall the agent.
# The calls are GC-safe so that the agent never holds up a collection.
gcsafe_sleep(s) = @ccall gc_safe=true usleep(round(UInt32, s * 1e6)::UInt32)::Cint

function rawwrite(fd::Cint, data::Vector{UInt8})
    off = 0
    deadline = time() + 5
    GC.@preserve data while off < length(data)
        r = @ccall gc_safe=true write(fd::Cint, (pointer(data) + off)::Ptr{UInt8}, (length(data) - off)::Csize_t)::Cssize_t
        if r < 0
            e = Libc.errno()
            (e == Libc.EAGAIN || e == Libc.EINTR) || return false
            (S.running && time() < deadline) || return false
            gcsafe_sleep(0.002)
        else
            off += r
        end
    end
    return true
end

function loop(fd::Cint)
    skip_task = UInt(pointer_from_objref(current_task()))
    io = IOBuffer()
    t = time()
    debug = get(ENV, "LIVECODEMAP_DEBUG", "") == "1"
    try
        while S.running
            gcsafe_sleep(S.interval)
            now = time()
            tick!(io, skip_task, now - t)
            # Not through stderr: a libuv write from this thread waits for the main thread.
            debug && rawwrite(Cint(2), Vector{UInt8}("livecodemap tick: waited $(round(now - t; digits=3)) s, work $(round(time() - now; digits=4)) s, $(io.size) bytes\n"))
            t = now
            if !rawwrite(fd, take!(io))
                S.running && @warn "LiveCodeMap: the server stopped reading; stopping" errno = Libc.errno()
                break
            end
            yield()  # let other tasks on this thread run
        end
    catch err
        @error "LiveCodeMap: agent failed" exception = (err, catch_backtrace())
    finally
        S.running = false
        CM.on && set_compile_lists(nothing, nothing)
        Profile.stop_timer()
    end
end

function start_agent(sock::TCPSocket, delay, interval, nbuf, compiles)
    tid = agent_thread()
    Profile.is_running() && Profile.stop_timer()
    Profile.init(n=nbuf, delay=delay)
    S.take = runtime_sym("libjulia-internal", :jl_profile_take_data)
    resize!(S.buf, S.take != C_NULL ? 1 << 20 : nbuf)
    S.gdblookupci = runtime_sym("libjulia-codegen", :jl_gdblookupci)
    S.workers = Set{Int32}(vcat(Threads.threadpooltids(:interactive), Threads.threadpooltids(:default)))
    scan_methods!()
    S.interval = interval
    S.delay = delay
    S.cursor = 0
    S.nsent = 0  # a new connection gets the whole map
    empty!(S.tree); empty!(S.newpaths)
    ROUND_TID[] = UInt(tid)
    ROUNDS[] = 0
    GCNUM[] = Base.gc_num()
    S.running = true
    io = IOBuffer()
    print(io, "{\"t\":\"hello\",\"delay\":", delay, ",\"main\":", Threads.threadid(), ",\"agent\":", tid,
          ",\"interactive\":", Threads.threadpooltids(:interactive), ",\"default\":", Threads.threadpooltids(:default),
          ",\"gcthreads\":", Threads.ngcthreads(), ",\"version\":\"", VERSION, "\",\"compiles\":", compiles,
          ",\"locked\":", S.take != C_NULL, "}\n")
    sendnodes(io)
    write(sock, take!(io))
    fd = reinterpret(Cint, Base._fd(sock))
    t = Task(() -> loop(fd))
    t.sticky = true
    ccall(:jl_set_task_tid, Cint, (Any, Cint), t, tid - 1)
    S.task = t
    S.sock = sock
    # A new connection starts its numbering of triggers again.
    reset_compiles!(compiles)
    # The first lookup in the system image reads its debug info, which takes seconds
    # when the file is not cached. Do it now, so that it can't hold up the first tick.
    for ip in backtrace()
        ip isa Ptr && ip_nodes(UInt(ip))
    end
    Profile.clear()
    Profile.start_timer()
    schedule(t)
    return t
end

function reset_compiles!(on)
    CM.on = on
    empty!(CM.waiting); empty!(CM.trigger_of); empty!(CM.pending)
    empty!(CM.bynode); empty!(CM.bytrigger); empty!(CM.trigger_ids); empty!(CM.triggers)
    CM.nsent = 0
    CM.inferred, CM.entrances, CM.spare_inferred, CM.spare_entrances = (sizehint!(Any[], LISTROOM) for _ in 1:4)
    on && set_compile_lists(CM.inferred, CM.entrances)
end

function runtime_sym(lib, sym)
    h = dlopen(lib; throw_error=false)
    h === nothing && return C_NULL
    return something(dlsym(h, sym; throw_error=false), C_NULL)
end

# Compile the agent's own code ahead of time. Otherwise the first ticks infer
# it inside the watched session, which shows up as compile activity and, on
# 1.12 and 1.13, holds the inference lock against the main thread.
precompile(start_agent, (TCPSocket, Float64, Float64, Int, Bool))
precompile(loop, (Cint,))
precompile(tick!, (IOBuffer, UInt, Float64))
precompile(drain!, (UInt,))
precompile(process!, (Vector{UInt}, Int, UInt))
precompile(ip_nodes, (UInt,))
precompile(scan_methods!, ())
precompile(sendnodes, (IOBuffer,))
precompile(sendpaths, (IOBuffer,))
precompile(writecompiles, (IOBuffer,))
precompile(writememory, (IOBuffer,))
precompile(compiles!, (Float64,))
precompile(llvm!, (Float64,))
precompile(trigger!, (Core.CodeInstance, Core.SimpleVector))
precompile(claim!, (Core.CodeInstance, Int32, IdDict{Any,Any}))
precompile(linfo_node, (Core.CodeInstance,))
precompile(frame_node, (StackFrame,))
precompile(rawwrite, (Cint, Vector{UInt8}))
precompile(reset_compiles!, (Bool,))
