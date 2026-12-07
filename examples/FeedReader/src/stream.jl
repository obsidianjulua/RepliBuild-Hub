# The callback chain: curl hands each downloaded chunk to a Julia write
# callback, which passes it straight to expat's streaming parser
# (XML_Parse(…, isFinal = 0)); expat calls back into Julia for every start tag,
# end tag and run of character data inside that same call. Two C libraries call
# into Julia, one nested in the other, once per chunk. Nothing holds the whole
# document: an item is built from the events as they arrive and handed to the
# sink when its end tag is seen.
#
#   curl_easy_perform / curl_multi_perform
#     └─ _on_chunk(ptr, size, nmemb, ::Stream)       CURLOPT_WRITEFUNCTION
#          └─ XML_Parse(parser, ptr, n, 0)
#               ├─ _on_start(::Stream, name, atts)   XML_SetElementHandler
#               ├─ _on_text(::Stream, s, len)        XML_SetCharacterDataHandler
#               └─ _on_end(::Stream, name)           → emit!(sink, item)
#
# Type stability: one `Stream{S}` is the user data of BOTH libraries
# (CURLOPT_WRITEDATA and XML_SetUserData get the same pointer_from_objref), and
# every @cfunction declares it as `Ref{Stream{S}}`, so each callback is compiled
# for the concrete sink type and receives the object itself. No closures (the
# `$f` form of @cfunction), no Any-typed hops, no dynamic dispatch per event.
#
# Exceptions never unwind through C. Each callback catches, records the first
# exception (and its backtrace), and:
#   * in an expat callback, calls XML_StopParser(parser, XML_FALSE), so XML_Parse
#     returns XML_STATUS_ERROR (XML_ERROR_ABORTED) without reporting more events;
#   * in the curl write callback, returns 0 — a short count — and curl fails the
#     transfer with CURLE_WRITE_ERROR.
# Once curl_easy_perform (or the multi transfer) is back in Julia, `check` throws
# the recorded exception itself: the original object, not a wrapper.
#
# Chunk boundaries fall anywhere: inside a tag, an entity, a UTF-8 sequence.
# expat buffers the unfinished token itself, but character data still arrives
# in pieces (every chunk boundary, every entity and CDATA edge splits it). So
# `_on_text` appends raw bytes to one growing buffer and the text is decoded
# once, at the element's end tag — never per piece.

_where(url::String) = isempty(url) ? "" : url * ": "    # parse_feed from memory has no URL

"""The transfer failed in curl (network, TLS, HTTP status ≥ 400, …)."""
struct FetchError <: Exception
    url::String
    code::Int                  # CURLcode
    message::String            # curl's error buffer, else curl_easy_strerror
    http_status::Int           # 0 when there was no HTTP response (file://, DNS…)
end
Base.showerror(io::IO, e::FetchError) =
    print(io, "FetchError: ", e.url, ": ", e.message, " (CURLcode ", e.code,
          e.http_status > 0 ? ", HTTP $(e.http_status)" : "", ")")

"""The document is not well-formed XML: expat's error code, message and position."""
struct FeedParseError <: Exception
    url::String
    code::Int                  # XML_Error
    message::String            # XML_ErrorString(code)
    line::Int
    column::Int
end
Base.showerror(io::IO, e::FeedParseError) =
    print(io, "FeedParseError: ", _where(e.url), e.message, " at line ", e.line,
          ", column ", e.column, " (XML_Error ", e.code, ")")

"""Well-formed XML whose root is neither RSS 2.0's `<rss>` nor Atom's `<feed>`."""
struct FeedFormatError <: Exception
    url::String
    root::String               # the root element as expat named it ("uri local")
end
Base.showerror(io::IO, e::FeedFormatError) =
    print(io, "FeedFormatError: ", _where(e.url), "not an RSS 2.0 or Atom 1.0 feed (root element ",
          repr(e.root), ")")

"""The body went past `max_bytes` (thrown from inside the write callback)."""
struct FeedTooLarge <: Exception
    url::String
    max_bytes::Int
end
Base.showerror(io::IO, e::FeedTooLarge) =
    print(io, "FeedTooLarge: ", e.url, " is larger than ", e.max_bytes, " bytes")

"""
    Stream{S}

The state both libraries call back into: the expat parser, where in the
document we are, the text being collected, the item being built, and how the
transfer ended. `sink::S` receives each finished `Item` through `emit!`.
"""
mutable struct Stream{S}
    parser::Ptr{X.XML_ParserStruct}
    sink::S
    url::String
    max_bytes::Int
    # where we are
    format::Symbol             # :unknown, :rss, :atom
    root::String
    depth::Int
    channel_depth::Int         # <channel> (RSS) or <feed> (Atom); 0 when outside
    item_depth::Int            # the open <item>/<entry>; 0 when outside
    author_depth::Int          # the open Atom <author> inside an entry; 0 when outside
    # text being collected
    cap::Int                   # EL_* of the element whose text we keep; EL_OTHER when none
    cap_depth::Int
    cap_html::Bool
    cap_xhtml::Bool
    text::Vector{UInt8}        # raw UTF-8 so far; decoded once, at the end tag
    # the item being built
    guid::String
    permalink::Bool
    title::String
    link::String
    link_rank::Int
    pub::String
    upd::String
    author::String
    summary::String
    summary_html::Bool
    content::String
    content_html::Bool
    # the feed
    f_title::String
    f_link::String
    f_link_rank::Int
    f_desc::String
    nitems::Int
    # how it ended
    err::Any                   # the first exception a callback caught, or nothing
    bt::Any
    xml_code::Int
    xml_line::Int
    xml_col::Int
    curl_code::Int
    http::Int
    curl_msg::String
    # counters
    chunks::Int
    bytes::Int
    events::Int
    measure::Bool              # count what the callbacks allocate, per chunk
    alloc::Int
    alloc_max::Int
    g0::Base.RefValue{Int64}
    g1::Base.RefValue{Int64}
    trace::Bool                # record each chunk's starting offset
    boundaries::Vector{Int}
end

"""Hand a finished item to the sink. A vector collects; a function is called."""
emit!(v::Vector{Item}, it::Item) = (push!(v, it); nothing)
emit!(f::F, it::Item) where {F<:Function} = (f(it); nothing)

"""
    Stream(sink; url = "", max_bytes = 64 MiB, measure = false, trace = false)

A fresh expat parser (namespace processing on) wired to callbacks for this sink
type. One document per stream; `free!` it when done (a finalizer does too).
"""
function Stream(sink::S; url::AbstractString = "", max_bytes::Integer = 64 << 20,
                measure::Bool = false, trace::Bool = false) where {S}
    p = X.XML_ParserCreateNS(C_NULL, UInt8(' '))
    p == C_NULL && throw(OutOfMemoryError())
    st = Stream{S}(p, sink, String(url), Int(max_bytes),
                   :unknown, "", 0, 0, 0, 0,
                   EL_OTHER, 0, false, false, sizehint!(UInt8[], 4096),
                   "", false, "", "", 0, "", "", "", "", false, "", false,
                   "", "", 0, "", 0,
                   nothing, nothing, 0, 0, 0, 0, 0, "",
                   0, 0, 0, measure, 0, 0, Ref{Int64}(0), Ref{Int64}(0), trace, Int[])
    X.XML_SetUserData(p, pointer_from_objref(st))
    X.XML_SetElementHandler(p, _start_cb(S), _end_cb(S))
    X.XML_SetCharacterDataHandler(p, _text_cb(S))
    finalizer(free!, st)
    return st
end

"""Release the expat parser. Safe to call twice."""
function free!(st::Stream)
    if st.parser != C_NULL
        X.XML_ParserFree(st.parser)
        st.parser = C_NULL
    end
    return nothing
end

@noinline function _fail!(st::Stream, e, bt, stop::Bool)
    if st.err === nothing
        st.err = e
        st.bt = bt
    end
    # XML_FALSE: not resumable. expat finishes the event it is in and returns
    # XML_STATUS_ERROR / XML_ERROR_ABORTED from XML_Parse.
    stop && st.parser != C_NULL && X.XML_StopParser(st.parser, 0x00)
    return nothing
end

function _xml_error!(st::Stream)
    p = st.parser
    st.xml_code = Int(Integer(X.XML_GetErrorCode(p)))
    st.xml_line = Int(X.XML_GetCurrentLineNumber(p))
    st.xml_col = Int(X.XML_GetCurrentColumnNumber(p))
    return nothing
end

# ── curl's write callback ───────────────────────────────────────────────────

"""
    feed!(st, ptr, n) -> n, or 0 to stop

One chunk into the parser: the body of curl's write callback, also called
directly by `parse_feed`. Returns `n` to go on, 0 to make curl stop with
CURLE_WRITE_ERROR (an exception in a callback, malformed XML, too large).
"""
function feed!(st::Stream, ptr::Ptr{UInt8}, n::Csize_t)::Csize_t
    (st.err === nothing && st.xml_code == 0) || return Csize_t(0)
    try
        st.measure && Base.gc_bytes(st.g0)
        st.chunks += 1
        st.trace && push!(st.boundaries, st.bytes)
        st.bytes += Int(n)
        st.bytes > st.max_bytes && throw(FeedTooLarge(st.url, st.max_bytes))
        ok = X.XML_Parse(st.parser, ptr, Cint(n), Cint(0)) == X.XML_STATUS_OK
        # An exception in an expat callback stopped the parser: that, not the
        # resulting XML_ERROR_ABORTED, is what happened.
        ok || st.err !== nothing || _xml_error!(st)
        if st.measure
            Base.gc_bytes(st.g1)
            a = Int(st.g1[] - st.g0[])
            st.alloc += a
            a > st.alloc_max && (st.alloc_max = a)
        end
        return ok ? n : Csize_t(0)
    catch e
        _fail!(st, e, catch_backtrace(), false)
        return Csize_t(0)
    end
end

_on_chunk(ptr::Ptr{UInt8}, size::Csize_t, nmemb::Csize_t, st::Stream)::Csize_t =
    feed!(st, ptr, size * nmemb)

# ── expat's callbacks ───────────────────────────────────────────────────────

@inline function _collect!(st::Stream, id::Int, d::Int, (html, xhtml)::Tuple{Bool,Bool})
    st.cap = id
    st.cap_depth = d
    st.cap_html = html
    st.cap_xhtml = xhtml
    empty!(st.text)
    return nothing
end

@inline _newline!(st::Stream) = (push!(st.text, UInt8('\n')); nothing)

# (html, xhtml) for an element's text. RSS description and content:encoded are
# HTML by convention; Atom says so in its `type` attribute.
function _text_kind(id::Int, atts::Ptr{Ptr{UInt8}})
    (id == EL_DESCRIPTION || id == EL_ENCODED) && return (true, false)
    if id == EL_A_TITLE || id == EL_A_SUMMARY || id == EL_A_CONTENT || id == EL_A_SUBTITLE
        t = attribute(atts, "type")
        (_attr_is(t, "html") || _attr_is(t, "text/html")) && return (true, false)
        (_attr_is(t, "xhtml") || _attr_is(t, "application/xhtml+xml")) && return (false, true)
    end
    return (false, false)
end

# Atom links: rel="alternate" (or no rel) is the page itself; self, enclosure
# and replies are not where a reader should go.
function _link_rank(atts::Ptr{Ptr{UInt8}})
    rel = attribute(atts, "rel")
    (rel == C_NULL || _attr_is(rel, "alternate")) && return 2
    (_attr_is(rel, "self") || _attr_is(rel, "enclosure") || _attr_is(rel, "replies") ||
     _attr_is(rel, "hub")) && return 0
    return 1
end

# Which elements count in which format. Atom uses its own namespace for
# everything, so a bare <title> inside <feed> is not its title; RSS takes its
# bare elements, the dc:/content: modules, and atom:link.
_wanted(fmt::Symbol, id::Int) =
    fmt === :atom ? id >= EL_ENCODED :
    fmt === :rss  ? (id < EL_FEED || id == EL_A_LINK) : false

function _reset_item!(st::Stream)
    st.guid = ""; st.permalink = false; st.title = ""; st.link = ""; st.link_rank = 0
    st.pub = ""; st.upd = ""; st.author = ""
    st.summary = ""; st.summary_html = false; st.content = ""; st.content_html = false
    return nothing
end

const _ITEM_TEXT = (EL_TITLE, EL_A_TITLE, EL_LINK, EL_A_ID, EL_PUBDATE, EL_A_PUBLISHED,
                    EL_DCDATE, EL_A_UPDATED, EL_AUTHOR, EL_DCCREATOR, EL_DESCRIPTION,
                    EL_A_SUMMARY, EL_ENCODED, EL_A_CONTENT)

function _on_start(st::Stream, name::Ptr{UInt8}, atts::Ptr{Ptr{UInt8}})
    st.err === nothing || return
    try
        st.events += 1
        d = (st.depth += 1)
        if st.cap != EL_OTHER
            # Markup inside text we are collecting (Atom type="xhtml"): the
            # characters are kept, block elements become line breaks.
            st.cap_xhtml && element_id(name) == EL_X_BLOCK && _newline!(st)
            return
        end
        id = element_id(name)
        if d == 1
            st.root = unsafe_string(name)
            if id == EL_RSS
                st.format = :rss
            elseif id == EL_FEED
                st.format = :atom
                st.channel_depth = 1
            end
            return
        end
        (id == EL_OTHER || !_wanted(st.format, id)) && return
        if st.item_depth == 0
            if (st.format === :rss && id == EL_ITEM) || (st.format === :atom && id == EL_ENTRY)
                st.item_depth = d
                _reset_item!(st)
            elseif st.format === :rss && id == EL_CHANNEL && st.channel_depth == 0
                st.channel_depth = d
            elseif st.channel_depth > 0 && d == st.channel_depth + 1
                if id == EL_TITLE || id == EL_A_TITLE || id == EL_LINK ||
                   id == EL_DESCRIPTION || id == EL_A_SUBTITLE
                    _collect!(st, id, d, _text_kind(id, atts))
                elseif id == EL_A_LINK
                    r = _link_rank(atts)
                    href = attribute(atts, "href")
                    if href != C_NULL && r > st.f_link_rank
                        st.f_link = unsafe_string(href)
                        st.f_link_rank = r
                    end
                end
            end
        elseif d == st.item_depth + 1
            if id == EL_A_LINK
                r = _link_rank(atts)
                href = attribute(atts, "href")
                if href != C_NULL && r > st.link_rank
                    st.link = unsafe_string(href)
                    st.link_rank = r
                end
            elseif id == EL_A_AUTHOR
                st.author_depth = d
            elseif id == EL_GUID
                st.permalink = !_attr_is(attribute(atts, "isPermaLink"), "false")
                _collect!(st, id, d, (false, false))
            elseif id == EL_A_CONTENT && attribute(atts, "src") != C_NULL
                # out-of-line content: nothing here to show
            elseif id in _ITEM_TEXT
                _collect!(st, id, d, _text_kind(id, atts))
            end
        elseif st.author_depth != 0 && d == st.author_depth + 1 && id == EL_A_NAME
            _collect!(st, id, d, (false, false))
        end
    catch e
        _fail!(st, e, catch_backtrace(), true)
    end
    return
end

function _on_text(st::Stream, s::Ptr{UInt8}, len::Cint)
    st.err === nothing || return
    try
        st.events += 1
        st.cap == EL_OTHER && return
        buf = st.text
        n0 = length(buf)
        resize!(buf, n0 + Int(len))          # amortised: grows to the longest text, then stays
        GC.@preserve buf unsafe_copyto!(pointer(buf, n0 + 1), s, Int(len))
    catch e
        _fail!(st, e, catch_backtrace(), true)
    end
    return
end

function _on_end(st::Stream, name::Ptr{UInt8})
    st.err === nothing || return
    try
        st.events += 1
        d = st.depth
        st.depth = d - 1
        if st.cap != EL_OTHER
            if d == st.cap_depth
                _store_text!(st)
                st.cap = EL_OTHER
            elseif st.cap_xhtml && element_id(name) == EL_X_BLOCK
                _newline!(st)
            end
            return
        end
        if d == st.item_depth
            st.item_depth = 0
            _emit_item!(st)
        elseif d == st.author_depth
            st.author_depth = 0
        elseif d == st.channel_depth
            st.channel_depth = 0
        end
    catch e
        _fail!(st, e, catch_backtrace(), true)
    end
    return
end

# The C-callable entry points, one set per sink type. The plain (non-`$`) form of
# @cfunction gives a raw pointer to a static, compiled-once thunk. (Defined
# after the functions they name: @cfunction resolves them where it is written.)
_start_cb(::Type{S}) where {S} = @cfunction(_on_start, Cvoid, (Ref{Stream{S}}, Ptr{UInt8}, Ptr{Ptr{UInt8}}))
_end_cb(::Type{S})   where {S} = @cfunction(_on_end, Cvoid, (Ref{Stream{S}}, Ptr{UInt8}))
_text_cb(::Type{S})  where {S} = @cfunction(_on_text, Cvoid, (Ref{Stream{S}}, Ptr{UInt8}, Cint))
_chunk_cb(::Type{S}) where {S} = @cfunction(_on_chunk, Csize_t, (Ptr{UInt8}, Csize_t, Csize_t, Ref{Stream{S}}))

# The collected text, decoded once, to wherever its element says.
function _store_text!(st::Stream)
    buf = st.text
    s = isempty(buf) ? "" : GC.@preserve(buf, unsafe_string(pointer(buf), length(buf)))
    empty!(buf)                              # keeps its capacity for the next element
    id = st.cap
    if st.item_depth != 0
        if id == EL_A_NAME
            isempty(st.author) && (st.author = squash(s))
        elseif id == EL_TITLE || id == EL_A_TITLE
            st.title = st.cap_html ? squash(html_to_text(s)) : squash(s)
        elseif id == EL_LINK
            st.link = squash(s)
            st.link_rank = 3
        elseif id == EL_GUID || id == EL_A_ID
            st.guid = squash(s)
        elseif id == EL_PUBDATE || id == EL_A_PUBLISHED
            st.pub = squash(s)
        elseif id == EL_DCDATE || id == EL_A_UPDATED
            st.upd = squash(s)
        elseif id == EL_AUTHOR || id == EL_DCCREATOR
            isempty(st.author) && (st.author = squash(s))
        elseif id == EL_DESCRIPTION || id == EL_A_SUMMARY
            st.summary = s
            st.summary_html = st.cap_html
        elseif id == EL_ENCODED || id == EL_A_CONTENT
            st.content = s
            st.content_html = st.cap_html
        end
    else
        if id == EL_TITLE || id == EL_A_TITLE
            st.f_title = st.cap_html ? squash(html_to_text(s)) : squash(s)
        elseif id == EL_LINK
            st.f_link = squash(s)
            st.f_link_rank = 3
        elseif id == EL_DESCRIPTION || id == EL_A_SUBTITLE
            st.f_desc = st.cap_html ? html_to_text(s) : squash_lines(s)
        end
    end
    return nothing
end

_plain(s::String, html::Bool) = isempty(s) ? s : html ? html_to_text(s) : squash_lines(s)

function _emit_item!(st::Stream)
    summary = isempty(st.summary) ? _plain(st.content, st.content_html) :
                                    _plain(st.summary, st.summary_html)
    link = st.link
    # RSS: a guid is a permalink unless it says isPermaLink="false"
    if isempty(link) && st.permalink && (startswith(st.guid, "http://") || startswith(st.guid, "https://"))
        link = st.guid
    end
    date = isempty(st.pub) ? st.upd : st.pub
    key = !isempty(st.guid) ? st.guid : !isempty(link) ? link : string(st.title, "|", date)
    item = Item(key, st.guid, st.title, link, date, parse_date(date), st.author, summary)
    st.nitems += 1
    emit!(st.sink, item)
    return nothing
end

# ── how a stream ends ───────────────────────────────────────────────────────

"""
    check(st)

After the transfer: throw what went wrong, most specific first. An exception a
callback caught is rethrown as itself; then expat's error; then curl's.
"""
function check(st::Stream)
    if st.err !== nothing
        @debug "FeedReader: rethrowing an exception caught in a C callback" exception = (st.err, st.bt)
        throw(st.err)
    end
    st.xml_code == 0 || throw(_parse_error(st))
    st.curl_code == 0 || throw(FetchError(st.url, st.curl_code, st.curl_msg, st.http))
    return nothing
end

_parse_error(st::Stream) =
    FeedParseError(st.url, st.xml_code, something(X.XML_ErrorString(X.XML_Error(st.xml_code)), "?"),
                   st.xml_line, st.xml_col)

"""
    finish!(st) -> st

Tell expat the document is complete (XML_Parse with isFinal = 1, which catches
a truncated document) and check that it was a feed.
"""
function finish!(st::Stream)
    check(st)
    ok = GC.@preserve st X.XML_Parse(st.parser, C_NULL, Cint(0), Cint(1)) == X.XML_STATUS_OK
    st.err === nothing || throw(st.err)      # a sink that threw on the last item
    ok || (_xml_error!(st); throw(_parse_error(st)))
    st.format === :unknown && throw(FeedFormatError(st.url, st.root))
    return st
end

Feed(st::Stream, items::Vector{Item}) =
    Feed(st.url, st.format, st.f_title, st.f_link, st.f_desc, items)

"""
    stats(st) -> NamedTuple

What the stream saw: chunks, bytes, expat events, items, and (when it was made
with `measure = true`) bytes allocated inside the callbacks, in total, per
chunk on average, and in the worst chunk.
"""
stats(st::Stream) = (chunks = st.chunks, bytes = st.bytes, events = st.events, items = st.nitems,
                     alloc = st.alloc, alloc_per_chunk = st.chunks == 0 ? 0.0 : st.alloc / st.chunks,
                     alloc_max = st.alloc_max)

# ── parsing from memory ─────────────────────────────────────────────────────

"""
    parse_feed(xml; chunk = 0, url = "", sink = Item[]) -> Feed

Parse a document already in memory, through the same `feed!` curl's callback
calls, `chunk` bytes at a time (0: all at once). For tests and for feeds read
some other way.
"""
function parse_feed(xml::Union{AbstractVector{UInt8},AbstractString}; chunk::Integer = 0,
                    url::AbstractString = "", sink = Item[], measure::Bool = false)
    bytes = xml isa AbstractString ? codeunits(String(xml)) : xml
    st = Stream(sink; url, measure)
    try
        n = length(bytes)
        step = chunk <= 0 ? max(n, 1) : Int(chunk)
        GC.@preserve bytes st begin
            p = pointer(bytes)
            i = 0
            while i < n
                k = min(step, n - i)
                feed!(st, p + i, Csize_t(k)) == k || break
                i += k
            end
        end
        finish!(st)
        return Feed(st, sink isa Vector{Item} ? sink : Item[])
    finally
        free!(st)
    end
end
