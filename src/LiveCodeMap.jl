"""
    LiveCodeMap

A live map of the code loaded in a Julia session, lit up by what is running,
compiling, collecting garbage or loading. Start it with [`LiveCodeMap.start`](@ref)
and open the printed address in a browser.
"""
module LiveCodeMap

using Profile, Sockets, Libdl
using Base.StackTraces: StackFrame

include("agent.jl")
include("server.jl")

const SERVER = Ref{Union{Nothing,Base.Process}}(nothing)

function tryconnect(host, port)
    try
        return connect(host, port)
    catch
        return nothing
    end
end

# The server gets its own process, so its work and allocations don't show up
# on the map. It loads this package from the same load path as this session.
function launch_server(port, http_port)
    log = joinpath(tempdir(), "livecodemap-server-$(getpid()).log")
    code = "using LiveCodeMap; LiveCodeMap.serve(agent_port=$port, http_port=$http_port)"
    cmd = `$(Base.julia_cmd()) --startup-file=no --threads=1 -e $code`
    env = copy(ENV)
    env["JULIA_LOAD_PATH"] = join(Base.load_path(), Sys.iswindows() ? ';' : ':')
    delete!(env, "JULIA_PROJECT")
    proc = run(pipeline(setenv(cmd, env); stdout=log, stderr=log); wait=false)
    SERVER[] = proc
    atexit(() -> process_running(proc) && kill(proc))
    t = time()
    while true
        sock = tryconnect("127.0.0.1", port)
        sock === nothing || return sock
        process_exited(proc) && error("LiveCodeMap: the server exited; see $log")
        time() - t > 60 && (kill(proc); error("LiveCodeMap: the server did not start; see $log"))
        sleep(0.1)
    end
end

"""
    LiveCodeMap.start(; port=7878, http_port=7879, open=false, compiles=true,
                    delay=0.001, interval=0.05)

Start watching this session. If no server is listening on `port`, start one
in a separate process, serving the map at `http://127.0.0.1:http_port`
(`open=true` opens it in a browser).

The sampling profiler takes a sample every `delay` seconds, and the counts
go to the server every `interval` seconds. With `compiles=true` each method
inferred or compiled is reported with its inference and LLVM time.

Julia needs an interactive thread besides the calling one for the agent, so
start it with `julia -t auto,2` or similar. The agent takes over the profiler:
don't use `@profile` while it runs. Stop with [`LiveCodeMap.stop`](@ref).
"""
function start(; host="127.0.0.1", port::Integer=7878, http_port::Integer=7879, open::Bool=false,
               compiles::Bool=true, delay::Real=0.001, interval::Real=0.05, nbuf::Integer=4_000_000)
    S.running && return S.task
    agent_thread()   # fail before starting a server
    sock = tryconnect(host, port)
    if sock === nothing
        host == "127.0.0.1" || error("LiveCodeMap: nothing is listening on $host:$port")
        sock = launch_server(port, http_port)
    end
    # The server answers at once: "ok" with its web page's port, or "busy" if
    # another session's agent is already connected.
    ack = readack(sock, 10.0)
    if !startswith(ack, "{\"t\":\"ok\"")
        close(sock)
        startswith(ack, "{\"t\":\"busy\"") &&
            error("LiveCodeMap: the server on port $port is already showing another session; stop that one or pick another port")
        error("LiveCodeMap: no answer from the server on port $port")
    end
    m = match(r"\"http\":(\d+)", ack)
    url = "http://127.0.0.1:$(m === nothing ? http_port : m[1])"
    t = start_agent(sock, Float64(delay), Float64(interval), nbuf, compiles)
    @info "LiveCodeMap: open $url" locked_drain = S.take != C_NULL
    open && openbrowser(url)
    return t
end

"""
    LiveCodeMap.stop(; server=false)

Stop the agent. With `server=true` also stop a server that `start` launched;
otherwise it stays up, with the last state on screen, until Julia exits.
"""
function readack(sock, secs)
    timer = Timer(_ -> close(sock), secs)
    line = try
        readline(sock)
    catch
        ""
    end
    close(timer)
    return line
end

function stop(; server::Bool=false)
    S.running = false
    S.task === nothing || wait(S.task)
    S.task = nothing
    S.sock === nothing || close(S.sock)
    S.sock = nothing
    if server && SERVER[] !== nothing
        kill(SERVER[])
        SERVER[] = nothing
    end
    return
end

function openbrowser(url)
    cmd = Sys.isapple() ? `open $url` : Sys.iswindows() ? `cmd /c start $url` : `xdg-open $url`
    try
        run(cmd; wait=false)
    catch err
        @warn "LiveCodeMap: could not open a browser" exception = err
    end
end

end # module
