# curl's side of the chain: an easy handle wired to a Stream, run either
# blocking (`fetch_feed`, curl_easy_perform) or many at once without blocking
# (`Fetcher`, curl's multi interface), which is what the window uses: each frame
# calls curl_multi_perform once, and whatever data has arrived goes through the
# same write → expat → Julia chain on the render thread, between two frames.
# curl here resolves names on its own thread (USE_RESOLV_THREADED in
# packages/curl/config), so nothing in a multi transfer blocks.

const USER_AGENT = "FeedReader/0.1 (RepliBuild-Hub example; libcurl 8.21)"

_ok(rc, what) = rc == C.CURLE_OK || error("curl_easy_setopt($what) failed: $(C.curl_easy_strerror(rc))")

"""Point an easy handle at `url` with `st` as the write callback's state."""
function _setup!(h::Ptr{Cvoid}, st::Stream{S}, url::AbstractString, errbuf::Vector{UInt8};
                 timeout::Integer = 30, connect_timeout::Integer = 10,
                 useragent::AbstractString = USER_AGENT) where {S}
    _ok(C.curl_easy_setopt_Cstring(h, C.CURLOPT_URL, String(url)), "URL")
    _ok(C.curl_easy_setopt_PtrCvoid(h, C.CURLOPT_WRITEFUNCTION, _chunk_cb(S)), "WRITEFUNCTION")
    _ok(C.curl_easy_setopt_PtrCvoid(h, C.CURLOPT_WRITEDATA, pointer_from_objref(st)), "WRITEDATA")
    _ok(C.curl_easy_setopt_PtrCvoid(h, C.CURLOPT_ERRORBUFFER, pointer(errbuf)), "ERRORBUFFER")
    _ok(C.curl_easy_setopt_Cstring(h, C.CURLOPT_USERAGENT, String(useragent)), "USERAGENT")
    # "" = every encoding this build decodes (gzip/deflate via zlib): curl
    # inflates before the write callback, so expat still sees XML.
    _ok(C.curl_easy_setopt_Cstring(h, C.CURLOPT_ACCEPT_ENCODING, ""), "ACCEPT_ENCODING")
    # A feed URL comes from whoever publishes the feed list: no telnet://,
    # dict://, gopher://… and redirects only ever to the web.
    _ok(C.curl_easy_setopt_Cstring(h, C.CURLOPT_PROTOCOLS_STR, "http,https,file"), "PROTOCOLS_STR")
    _ok(C.curl_easy_setopt_Cstring(h, C.CURLOPT_REDIR_PROTOCOLS_STR, "http,https"), "REDIR_PROTOCOLS_STR")
    _ok(C.curl_easy_setopt_Clong(h, C.CURLOPT_FOLLOWLOCATION, 1), "FOLLOWLOCATION")
    _ok(C.curl_easy_setopt_Clong(h, C.CURLOPT_MAXREDIRS, 5), "MAXREDIRS")
    _ok(C.curl_easy_setopt_Clong(h, C.CURLOPT_FAILONERROR, 1), "FAILONERROR")   # no parsing error pages
    _ok(C.curl_easy_setopt_Clong(h, C.CURLOPT_NOSIGNAL, 1), "NOSIGNAL")
    _ok(C.curl_easy_setopt_Clong(h, C.CURLOPT_TIMEOUT, timeout), "TIMEOUT")
    _ok(C.curl_easy_setopt_Clong(h, C.CURLOPT_CONNECTTIMEOUT, connect_timeout), "CONNECTTIMEOUT")
    return h
end

_errbuf() = zeros(UInt8, 256)       # CURL_ERROR_SIZE

# What curl said, kept on the stream for `check`.
function _record!(st::Stream, h::Ptr{Cvoid}, code, errbuf::Vector{UInt8})
    st.curl_code = Int(Integer(code))
    r = Ref{Clong}(0)
    GC.@preserve r C.curl_easy_getinfo_PtrCvoid(h, C.CURLINFO_RESPONSE_CODE,
                                                Ptr{Cvoid}(Base.unsafe_convert(Ptr{Clong}, r)))
    st.http = Int(r[])
    if st.curl_code != 0
        detail = GC.@preserve errbuf unsafe_string(pointer(errbuf))
        st.curl_msg = isempty(detail) ? something(C.curl_easy_strerror(code), "curl error") : detail
    end
    return nothing
end

"""
    transfer!(st, url; timeout = 30, connect_timeout = 10) -> CURLcode

Run one blocking transfer into `st` and return curl's result. Throws nothing
on its own account: whatever happened is on `st` for `check`.
"""
function transfer!(st::Stream, url::AbstractString; kw...)
    h = C.curl_easy_init()
    h == C_NULL && error("curl_easy_init failed")
    errbuf = _errbuf()
    try
        _setup!(h, st, url, errbuf; kw...)
        code = GC.@preserve st errbuf C.curl_easy_perform(h)
        _record!(st, h, code, errbuf)
        return code
    finally
        C.curl_easy_cleanup(h)
    end
end

"""
    fetch_feed(url; sink = Item[], timeout = 30, max_bytes = 64 MiB, measure = false) -> Feed

Download and parse a feed, the document streaming through the parser as it
arrives. Throws `FetchError`, `FeedParseError`, `FeedFormatError`,
`FeedTooLarge`, or whatever a `sink` function threw (as itself).

`fetch_feed(url; stats = true)` returns `(feed, stats)` instead, with the
stream's counters (see `FeedReader.stats`).
"""
function fetch_feed(url::AbstractString; sink = Item[], max_bytes::Integer = 64 << 20,
                    measure::Bool = false, trace::Bool = false, stats::Bool = false, kw...)
    st = Stream(sink; url, max_bytes, measure, trace)
    try
        transfer!(st, url; kw...)
        check(st)
        finish!(st)
        feed = Feed(st, sink isa Vector{Item} ? sink : Item[])
        return stats ? (feed, merge(FeedReader.stats(st), (boundaries = st.boundaries,))) : feed
    finally
        free!(st)
    end
end

# ── many at once, without blocking ──────────────────────────────────────────

mutable struct Job
    tag::Int
    url::String
    easy::Ptr{Cvoid}
    items::Vector{Item}
    st::Stream{Vector{Item}}
    errbuf::Vector{UInt8}
end

"""
    Fetcher()

A curl multi handle and the transfers on it. `start!` adds one, `poll!` drives
them all a step without blocking and returns the ones that finished, `wait!`
sleeps until there is something to do. Every Job (stream, items, error buffer)
is referenced from here for as long as curl may call back into it.
"""
mutable struct Fetcher
    multi::Ptr{Cvoid}
    jobs::Vector{Job}
    running::Base.RefValue{Cint}
    left::Base.RefValue{Cint}
end

function Fetcher()
    m = C.curl_multi_init()
    m == C_NULL && error("curl_multi_init failed")
    f = Fetcher(m, Job[], Ref{Cint}(0), Ref{Cint}(0))
    finalizer(close, f)
    return f
end

Base.isempty(f::Fetcher) = isempty(f.jobs)
busy(f::Fetcher, tag::Integer) = any(j -> j.tag == tag, f.jobs)

"""Start fetching `url`; `tag` comes back with its result."""
function start!(f::Fetcher, tag::Integer, url::AbstractString; max_bytes::Integer = 64 << 20, kw...)
    items = Item[]
    st = Stream(items; url, max_bytes)
    h = C.curl_easy_init()
    h == C_NULL && (free!(st); error("curl_easy_init failed"))
    errbuf = _errbuf()
    try
        _setup!(h, st, url, errbuf; kw...)
        rc = C.curl_multi_add_handle(f.multi, h)
        rc == C.CURLM_OK || error("curl_multi_add_handle failed: $(Integer(rc))")
    catch
        C.curl_easy_cleanup(h)
        free!(st)
        rethrow()
    end
    push!(f.jobs, Job(Int(tag), String(url), h, items, st, errbuf))
    return f
end

"""
    poll!(f) -> Vector{Tuple{Int,String,Any}}

Let curl do whatever it can right now (the write → expat → Julia callbacks run
inside this call) and return `(tag, url, result)` for each transfer that
finished: `result` is a `Feed`, or the exception that ended it.
"""
function poll!(f::Fetcher)
    done = Tuple{Int,String,Any}[]
    isempty(f.jobs) && return done
    C.curl_multi_perform(f.multi, f.running)
    while (p = C.curl_multi_info_read(f.multi, f.left)) != C_NULL
        msg = unsafe_load(p)
        msg.msg == C.CURLMSG_DONE || continue
        k = findfirst(j -> j.easy == msg.easy_handle, f.jobs)
        k === nothing && continue
        job = f.jobs[k]
        deleteat!(f.jobs, k)
        C.curl_multi_remove_handle(f.multi, job.easy)
        _record!(job.st, job.easy, msg.data.result, job.errbuf)
        C.curl_easy_cleanup(job.easy)
        res = try
            check(job.st)
            finish!(job.st)
            Feed(job.st, job.items)
        catch e
            e isa InterruptException && rethrow()
            e
        finally
            free!(job.st)
        end
        push!(done, (job.tag, job.url, res))
    end
    return done
end

"""Block until a transfer has something to do, at most `ms` milliseconds."""
wait!(f::Fetcher, ms::Integer) =
    (isempty(f.jobs) || C.curl_multi_poll(f.multi, C_NULL, 0, ms, C_NULL); nothing)

function Base.close(f::Fetcher)
    f.multi == C_NULL && return
    for job in f.jobs
        C.curl_multi_remove_handle(f.multi, job.easy)
        C.curl_easy_cleanup(job.easy)
        free!(job.st)
    end
    empty!(f.jobs)
    C.curl_multi_cleanup(f.multi)
    f.multi = C_NULL
    return
end

"""
    fetch_feeds(urls; timeout = 30) -> Vector{Any}

Fetch several feeds at once on one multi handle. Each result is a `Feed` or the
exception that ended that transfer; one failing does not stop the others.
"""
function fetch_feeds(urls::AbstractVector{<:AbstractString}; kw...)
    results = Vector{Any}(nothing, length(urls))
    f = Fetcher()
    try
        for (i, u) in enumerate(urls)
            start!(f, i, u; kw...)
        end
        while !isempty(f)
            for (i, _, r) in poll!(f)
                results[i] = r
            end
            wait!(f, 200)
        end
    finally
        close(f)
    end
    return results
end
