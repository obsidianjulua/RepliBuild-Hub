# A tiny HTTP/1.1 server for the tests, run as its own process:
#
#   julia server.jl <dir>      → prints "PORT <n>", serves <dir> on 127.0.0.1:<n>
#                                until its stdin closes
#
# A separate process because curl_easy_perform blocks the thread that calls
# it: a server task in the test process would never get to run.
#
# `GET /<file>?chunk=K&delay=MS` sends the body K bytes at a time, flushing
# each piece with Nagle off and sleeping MS milliseconds between them, so
# curl's write callback really does see pieces that end mid-tag, mid-entity and
# mid-UTF-8 sequence. No `chunk`: the body goes in one write. A missing file
# gets a 404.

using Sockets

const DIR = abspath(ARGS[1])

function query(q::AbstractString)
    d = Dict{String,String}()
    for kv in split(q, '&'; keepempty = false)
        k, v = occursin('=', kv) ? split(kv, '='; limit = 2) : (kv, "")
        d[k] = v
    end
    return d
end

function respond(sock::TCPSocket)
    try
        line = readline(sock)
        while !isempty(strip(readline(sock)))            # headers: ignored
        end
        parts = split(line)
        length(parts) >= 2 || return
        target = parts[2]
        path, q = occursin('?', target) ? split(target, '?'; limit = 2) : (target, "")
        opts = query(q)
        file = normpath(joinpath(DIR, lstrip(path, '/')))
        if !startswith(file, DIR) || !isfile(file)
            write(sock, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnot found")
            return
        end
        body = read(file)
        write(sock, "HTTP/1.1 200 OK\r\nContent-Type: application/xml; charset=utf-8\r\n" *
                    "Content-Length: $(length(body))\r\nConnection: close\r\n\r\n")
        flush(sock)
        k = parse(Int, get(opts, "chunk", "0"))
        delay = parse(Int, get(opts, "delay", "0")) / 1000
        if k <= 0
            write(sock, body)
        else
            Sockets.nagle(sock, false)
            for i in 1:k:length(body)
                write(sock, view(body, i:min(i + k - 1, length(body))))
                flush(sock)
                delay > 0 && sleep(delay)
            end
        end
        flush(sock)
    catch e
        e isa Base.IOError || e isa EOFError || @warn "server" exception = e
    finally
        close(sock)
    end
end

srv = listen(Sockets.localhost, 0)
println("PORT ", Int(getsockname(srv)[2]))
flush(stdout)
@async begin
    try
        read(stdin)                 # the test closes our stdin when it is done
    catch
    end
    exit(0)
end
while true
    sock = try
        accept(srv)
    catch
        break
    end
    @async respond(sock)
end
