using LiveCodeMap, Sockets, Test

const PROJECT = dirname(@__DIR__)

function freeports(n)
    socks = [listenany(Sockets.localhost, 20000) for _ in 1:n]
    foreach(close ∘ last, socks)
    return [Int(first(s)) for s in socks]
end

julia(threads, code) = `$(Base.julia_cmd()) --startup-file=no --project=$PROJECT -t $threads -e $code`

@testset "agent streams samples and compile events" begin
    port, srv = listenany(Sockets.localhost, 20000)
    code = """
        using LiveCodeMap
        LiveCodeMap.start(port = $port, interval = 0.05)
        crunch(x) = sum(x .* 2)
        function driver()
            t = time()
            while time() - t < 2
                # each new tuple type makes new methods to infer and compile
                crunch(Tuple(rand((1, 1.0, Int8(1), 1f0), rand(5:12))))
            end
        end
        driver()
        GC.gc()
        sleep(0.2)
        LiveCodeMap.stop()
        """
    log = tempname()
    proc = run(pipeline(julia("1,2", code); stderr = log); wait = false)
    sock = accept(srv)
    println(sock, "{\"t\":\"ok\",\"http\":1}")
    lines = String[]
    while !eof(sock)
        push!(lines, readline(sock))
    end
    wait(proc)
    success(proc) || print(read(log, String))
    @test success(proc)
    @test startswith(lines[1], "{\"t\":\"hello\"")
    @test occursin("\"compiles\":true", lines[1])
    @test any(l -> startswith(l, "{\"t\":\"nodes\""), lines)
    ticks = filter(l -> startswith(l, "{\"t\":\"tick\""), lines)
    @test length(ticks) > 10
    @test any(l -> occursin(r"\"rounds\":[1-9]", l), ticks)
    @test any(l -> !occursin("\"self\":[]", l), ticks)
    @test any(l -> !occursin("\"compiles\":[]", l), ticks)
    memory = [parse.(Float64, split(match(r"\"memory\":\[([^\]]+)\]", l)[1], ',')) for l in ticks]
    @test all(m -> length(m) == 6 && m[1] > 0 && m[2] >= 0 && m[6] > 0, memory)
    @test sum(m -> m[2], memory) > 10^6
    @test any(m -> m[3] >= 1 && m[4] >= 1 && m[5] > 0, memory)   # the full collection at the end
    # entries are [node, count, inference ms, LLVM ms]; LLVM time arrives
    # after inference, and only for code that is not inlined
    compiles = [parse.(Float64, split(m[1], ',')) for l in ticks
                for m in eachmatch(r"\"compiles\":\[([^\]]+)\]", l)]
    @test any(c -> any(>(0), c[3:4:end]), compiles)
    @test any(c -> any(>(0), c[4:4:end]), compiles)
    # Call paths are numbered without gaps, and each tick counts all its samples on them.
    paths = Int[]
    for l in filter(startswith("{\"t\":\"paths\""), lines)
        @test parse(Int, match(r"\"base\":(\d+)", l)[1]) == length(paths) ÷ 2 + 1
        append!(paths, parse.(Int, split(match(r"\"paths\":\[([^\]]+)\]", l)[1], ',')))
    end
    samples(l, field) = [parse.(Int, split(s, ',')) for s in (match(Regex("\"$field\":\\[([^\\]]*)\\]"), l)[1],) if !isempty(s)]
    for l in ticks, c in samples(l, "leaves")
        @test sum(c[4:4:end]) == parse(Int, match(r"\"n\":(\d+)", l)[1])
        @test all(p -> 1 <= p <= length(paths) ÷ 2, c[1:4:end])
    end
    @test all(i -> paths[2i-1] < i, 1:length(paths)÷2)
    # `driver` is reported as what triggered compiling `crunch` and its callees
    driver = only(m[1] for l in lines for m in eachmatch(r"\[(\d+),0,\"Main\",\"Main\",\"[^\"]*\",\d+,\"driver\"\]", l))
    trig = [m[1] for l in ticks for m in eachmatch(Regex("\\[(\\d+),\"\",\\[$driver[,\\]]"), l)]
    @test !isempty(trig)
    trigsecs = [m[1] for l in ticks for m in eachmatch(r"\"triggers\":(\[.*\])\}$", l)]
    @test any(s -> any(k -> occursin(Regex("\\[$k,\\d+,[1-9]"), s), trig), trigsecs)
    # ... and most samples are on call paths that go through it
    through(p) = p != 0 && (paths[2p] == parse(Int, driver) || through(paths[2p-1]))
    counts = reduce(vcat, (c for l in ticks for c in samples(l, "leaves")))
    @test sum(counts[i+3] for i in 1:4:length(counts) if through(counts[i])) > sum(counts[4:4:end]) / 2
end

@testset "agent needs a spare interactive thread" begin
    out = IOBuffer()
    proc = run(pipeline(ignorestatus(julia("2", "using LiveCodeMap; LiveCodeMap.start()")); stderr = out))
    @test !success(proc)
    @test occursin("interactive thread", String(take!(out)))
end

@testset "restarted call paths replace the old ones" begin
    hub = LiveCodeMap.Hub()
    lines = ["{\"t\":\"nodes\",\"nodes\":[]}"; ["{\"t\":\"paths\",\"base\":$b,\"paths\":[0,1]}" for b in (1, 2, 1)]]
    foreach(l -> LiveCodeMap.broadcast_line(hub, l), lines)
    @test hub.maplines == lines[[1, 4]]
end

@testset "server relays to browsers" begin
    aport, hport = freeports(2)
    server = run(pipeline(`$(Base.julia_cmd()) --startup-file=no --project=$PROJECT -m LiveCodeMap --agent-port $aport --http-port $hport`;
                          stdout = devnull, stderr = devnull); wait = false)
    t = time()
    agent = nothing
    while agent === nothing
        time() - t > 60 && error("server did not start")
        sleep(0.05)
        agent = LiveCodeMap.tryconnect("127.0.0.1", aport)
    end
    @test readline(agent) == "{\"t\":\"ok\",\"http\":$hport}"
    # A second agent is turned away rather than left waiting.
    other = LiveCodeMap.tryconnect("127.0.0.1", aport)
    @test readline(other) == "{\"t\":\"busy\"}"
    println(agent, "{\"t\":\"hello\",\"main\":1}")
    # more map lines than a browser's queue holds
    nodelines = ["{\"t\":\"nodes\",\"nodes\":[],\"i\":$i}" for i in 1:2500]
    foreach(l -> println(agent, l), nodelines)
    flush(agent)
    sleep(0.5)
    # A browser that connects late still gets the map.
    browser = connect(hport)
    write(browser, "GET /events HTTP/1.1\r\nHost: x\r\n\r\n")
    @test startswith(readline(browser), "HTTP/1.1 200")
    while !isempty(readline(browser)) end
    events = String[]
    while length(events) < 2 + length(nodelines)
        l = readline(browser)
        startswith(l, "data: ") && push!(events, l[7:end])
    end
    @test events == ["{\"t\":\"reset\"}"; "{\"t\":\"hello\",\"main\":1}"; nodelines]
    println(agent, "{\"t\":\"tick\",\"dt\":0.05}")
    flush(agent)
    l = ""
    while !startswith(l, "data: ")
        l = readline(browser)
    end
    @test l == "data: {\"t\":\"tick\",\"dt\":0.05}"
    for (path, type, text) in (("/", "text/html", "<title>LiveCodeMap"), ("/view3d.js", "text/javascript", "const View3D"))
        page = connect(hport)
        write(page, "GET $path HTTP/1.1\r\nHost: x\r\n\r\n")
        response = read(page, String)
        @test occursin("Content-Type: $type", response)
        @test occursin(text, response)
    end
    close(agent); close(browser)
    kill(server)
end
