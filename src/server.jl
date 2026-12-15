# The server runs in its own process, between the agent and the browser. It
# serves one agent at a time and turns others away, keeps the node list so a browser that connects
# late still gets the whole map, and forwards every message to browsers as
# server-sent events.

const ASSETS = joinpath(dirname(@__DIR__), "assets")

mutable struct Hub
    lock::ReentrantLock
    maplines::Vector{String}          # "hello", "nodes" and "paths" messages, replayed to new browsers
    # Each browser has its own queue and writer task, so a slow or frozen tab
    # can't hold up reading from the agent.
    clients::Dict{TCPSocket,Channel{String}}
    agent::Union{Nothing,TCPSocket}
end
Hub() = Hub(ReentrantLock(), String[], Dict{TCPSocket,Channel{String}}(), nothing)

const QUEUE = 2000

function add_client(hub::Hub, c::TCPSocket)
    ch = Channel{String}(QUEUE)
    # The map so far is sent first, outside the lock: it can be far longer than the queue.
    snapshot = @lock hub.lock begin
        hub.clients[c] = ch
        copy(hub.maplines)
    end
    errormonitor(@async try
        write(c, "data: {\"t\":\"reset\"}\n\n")
        for line in snapshot
            write(c, "data: ", line, "\n\n")
        end
        for line in ch
            write(c, "data: ", line, "\n\n")
        end
    catch
    finally
        @lock hub.lock delete!(hub.clients, c)
        close(c)
    end)
end

function broadcast_line(hub::Hub, line::String)
    @lock hub.lock begin
        # The agent has started its call paths again, so the old ones are no longer needed.
        startswith(line, "{\"t\":\"paths\",\"base\":1,") && filter!(!startswith("{\"t\":\"paths\""), hub.maplines)
        any(t -> startswith(line, "{\"t\":\"$t\""), ("hello", "nodes", "paths")) && push!(hub.maplines, line)
        for (c, ch) in hub.clients
            isopen(ch) || continue
            # A browser that falls this far behind is dropped; its writer task removes it.
            Base.n_avail(ch) >= QUEUE - 1 ? close(ch) : put!(ch, line)
        end
    end
end

function reset_map(hub::Hub)
    @lock hub.lock empty!(hub.maplines)
    broadcast_line(hub, "{\"t\":\"reset\"}")
end

function handle_agent(hub::Hub, sock, rec, http_port)
    # One agent at a time. Answer either way, so that `start` doesn't wait on a busy server.
    busy = @lock hub.lock begin
        b = hub.agent !== nothing
        b || (hub.agent = sock)
        b
    end
    if busy
        try write(sock, "{\"t\":\"busy\"}\n") catch end
        close(sock)
        return
    end
    write(sock, "{\"t\":\"ok\",\"http\":$http_port}\n")
    @info "LiveCodeMap: agent connected"
    reset_map(hub)
    rec === nothing || println(rec, "{\"t\":\"reset\"}")
    try
        while !eof(sock)
            line = readline(sock)
            isempty(line) && continue
            rec === nothing || println(rec, line)
            broadcast_line(hub, line)
        end
    catch err
        err isa Base.IOError || @warn "LiveCodeMap: agent stream failed" exception = err
    finally
        rec === nothing || flush(rec)
        @lock hub.lock hub.agent = nothing
        close(sock)
        @info "LiveCodeMap: agent disconnected"
    end
end

function replay(hub::Hub, file)
    while true
        reset_map(hub)
        for line in eachline(file)
            if startswith(line, "{\"t\":\"tick\"")
                m = match(r"\"dt\":([0-9.eE+-]+)", line)
                sleep(m === nothing ? 0.05 : parse(Float64, m[1]))
            elseif startswith(line, "{\"t\":\"reset\"")
                reset_map(hub)   # a new session in the recording
                continue
            end
            broadcast_line(hub, line)
        end
        sleep(2)
    end
end

function handle_http(hub::Hub, c)
    try
        req = readline(c)
        while !isempty(readline(c)) end
        path = split(req)[2]
        if path == "/events"
            write(c, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n")
            add_client(hub, c)
            return
        end
        file, type = path == "/view3d.js" ? ("view3d.js", "text/javascript") : ("index.html", "text/html")
        body = read(joinpath(ASSETS, file))
        write(c, "HTTP/1.1 200 OK\r\nContent-Type: $type; charset=utf-8\r\nContent-Length: $(length(body))\r\nConnection: close\r\n\r\n")
        write(c, body)
        close(c)
    catch
        close(c)
    end
end

"""
    LiveCodeMap.serve(; agent_port=7878, http_port=7879, record=nothing, replay=nothing)

Run the LiveCodeMap server in this process until it is interrupted. Usually it is
started for you by [`LiveCodeMap.start`](@ref), in a separate process. Run it
yourself to keep one server across several watched sessions, to save the
stream with `record` (JSON lines, appended), or to play a saved stream back
with `replay`. Also available as `julia -m LiveCodeMap [--record FILE | --replay FILE]`.
"""
function serve(; agent_port::Integer=7878, http_port::Integer=7879, record=nothing, replay=nothing)
    hub = Hub()
    http = listen(Sockets.localhost, http_port)
    errormonitor(@async while true
        c = accept(http)
        @async handle_http(hub, c)
    end)
    println("LiveCodeMap: open http://127.0.0.1:$http_port")
    replay === nothing || return LiveCodeMap.replay(hub, replay)
    agents = listen(Sockets.localhost, agent_port)
    println("LiveCodeMap: waiting for an agent on port $agent_port")
    rec = record === nothing ? nothing : open(record, "a")
    try
        while true
            sock = accept(agents)
            errormonitor(@async handle_agent(hub, sock, rec, http_port))
        end
    finally
        rec === nothing || close(rec)
    end
end

function (@main)(args)
    argval(name, default) = (i = findfirst(==(name), args); i === nothing ? default : args[i+1])
    serve(; agent_port=parse(Int, argval("--agent-port", "7878")),
            http_port=parse(Int, argval("--http-port", "7879")),
            record=argval("--record", nothing), replay=argval("--replay", nothing))
    return 0
end
