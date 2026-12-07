# FeedReader tests. Offline: fixtures over file:// and over a local HTTP server
# (server.jl, its own process) that can send a body a few bytes at a time.
#
#   julia --project=examples/FeedReader -e 'using Pkg; Pkg.test()'
#
# The window test needs an X display (DISPLAY=:1 is Xwayland here) and is
# skipped without one.

using Test
using FeedReader
import FeedReader: C, X, Stream, transfer!, check, finish!, free!

const FIX = joinpath(@__DIR__, "fixtures")
fileurl(path) = "file://" * path
fixture(n) = fileurl(joinpath(FIX, n))

# ── generated documents ─────────────────────────────────────────────────────

# n items of the kind a real feed has: escaped HTML in CDATA, entities,
# multi-byte UTF-8 in every text field.
function big_feed(n)
    io = IOBuffer()
    print(io, """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/"><channel>
    <title>Big ✓</title><link>https://big.example/</link><description>Generated</description>
    """)
    for i in 1:n
        h, m = divrem(i, 60)
        print(io, "<item><title>Item $i: naïve café 日本 🎉 &amp; more</title>",
              "<link>https://big.example/$i</link><guid isPermaLink=\"false\">big-$i</guid>",
              "<pubDate>Thu, 01 Jan 2026 ", lpad(h % 24, 2, '0'), ":", lpad(m, 2, '0'), ":00 GMT</pubDate>",
              "<dc:creator>Zoë</dc:creator><description><![CDATA[<p>Paragraph <b>$i</b> with ",
              "&amp; entities &#8212; and ünïcödé.</p><ul><li>a</li><li>b</li></ul>]]></description></item>\n")
    end
    print(io, "</channel></rss>\n")
    return String(take!(io))
end

# Mostly text the reader does not keep (a foreign element, thousands of times),
# then one item: the chunks in the middle exercise every callback and should
# allocate nothing at all.
function steady_feed(n)
    io = IOBuffer()
    print(io, """<?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel><title>Steady</title><x:pad xmlns:x="urn:pad">
    """)
    for _ in 1:n
        print(io, "<x:p a=\"1\">lorem ipsum dolor sit amet &amp; 日本語 é</x:p>\n")
    end
    print(io, "</x:pad><item><title>only</title><guid>g</guid></item></channel></rss>\n")
    return String(take!(io))
end

# ── the server ──────────────────────────────────────────────────────────────

const SRV_DIR = mktempdir()
for f in readdir(FIX)
    cp(joinpath(FIX, f), joinpath(SRV_DIR, f))
end
const BIG = big_feed(400)
const STEADY = steady_feed(3000)
write(joinpath(SRV_DIR, "big.xml"), BIG)
write(joinpath(SRV_DIR, "steady.xml"), STEADY)

const SERVER = open(`$(Base.julia_cmd()) --startup-file=no $(joinpath(@__DIR__, "server.jl")) $SRV_DIR`, "r+")
const PORT = let line = readline(SERVER)
    startswith(line, "PORT ") || error("test server did not start: $(repr(line))")
    parse(Int, line[6:end])
end
http(n; chunk = 0, delay = 0) =
    "http://127.0.0.1:$PORT/$n" * (chunk > 0 ? "?chunk=$chunk&delay=$delay" : "")

struct Boom <: Exception
    n::Int
end

same_items(a::Feed, b::Feed) = a.items == b.items && (a.format, a.title, a.link, a.description) ==
                                                     (b.format, b.title, b.link, b.description)

# Where the chunk boundaries landed, from a traced fetch: how many chunks
# started mid-tag, mid-entity, or inside a UTF-8 sequence.
function boundary_kinds(body::Vector{UInt8}, starts::Vector{Int})
    tag = ent = utf = 0
    for b in starts
        b == 0 && continue
        0x80 <= body[b + 1] <= 0xbf && (utf += 1)
        lt = findprev(==(UInt8('<')), body, b); gt = findprev(==(UInt8('>')), body, b)
        lt !== nothing && (gt === nothing || lt > gt) && (tag += 1)
        amp = findprev(==(UInt8('&')), body, b); semi = findprev(==(UInt8(';')), body, b)
        amp !== nothing && b - amp < 9 && (semi === nothing || amp > semi) && (ent += 1)
    end
    return (tag = tag, entity = ent, utf8 = utf)
end

@testset "FeedReader" begin

@testset "RSS 2.0" begin
    f = fetch_feed(fixture("rss.xml"))
    @test f.format === :rss
    @test f.title == "Café & Bücher — ein Testfeed"
    @test f.link == "https://example.org/"                     # not <image><link>
    @test f.description == "Entities and ünïcödé: 日本語, Ελληνικά, 🎉"
    @test length(f.items) == 4
    a, b, c, d = f.items
    @test a.key == "post-1" && a.guid == "post-1"
    @test a.title == "First post: naïve café"                  # not <media:title>
    @test a.link == "https://example.org/posts/1"
    @test a.published == 1055217600                             # 2003-06-10T04:00:00Z
    @test a.author == "Zoë Ångström"                            # dc:creator
    @test a.summary == "Hello world & friends.\n\nSecond paragraph — with a dash."   # CDATA HTML
    @test b.title == "Second: 日本語のタイトル 🎉"
    @test b.published == 1055316600                             # 09:30 +0200
    @test b.summary == "• one\n• two & three"                   # escaped HTML, script dropped
    @test c.key == "https://example.org/posts/3"                # no guid: the link
    @test c.published == 1055404800                             # dc:date
    @test c.summary == "Only content:encoded, no description. Ελληνικά."
    @test d.link == "https://example.org/posts/4"               # a permalink guid
    @test d.published == 0 && d.date == ""
    @test d.summary == "Plain text with a 😀 and é."            # character references
end

@testset "Atom 1.0" begin
    f = fetch_feed(fixture("atom.xml"))
    @test f.format === :atom
    @test f.title == "Atom Example ✓"
    @test f.link == "https://atom.example/"                     # alternate beats self
    @test f.description == "A subtitle with markup"             # type="html"
    a, b, c = f.items
    @test a.key == "tag:atom.example,2005:1"
    @test a.title == "Entry one & more"                         # type="html" title
    @test a.link == "https://atom.example/1"                    # not the enclosure
    @test a.published == 1071318569                             # <published>, -04:00
    @test a.author == "Mark"
    @test a.summary == "Plain text summary: 5 < 6 and “quotes”." # type="text": no tag stripping
    @test b.published == 1122847200                             # <updated> with fraction and +02:00
    @test b.summary == "First paragraph.\n\nSecond, with 日本語." # type="xhtml"
    @test c.link == "https://other.example/x"                   # the only link, rel="related"
    @test c.summary == "HTML content link"
end

@testset "namespaces by URI, not prefix" begin
    f = fetch_feed(fixture("atom-prefixed.xml"))
    @test f.format === :atom
    @test f.title == "Prefixed"                                 # not x:title, not a bare <title>
    @test length(f.items) == 1
    @test f.items[1].title == "Only entry"
    @test f.items[1].link == "https://prefixed.example/1"
    @test f.items[1].published == 1577836800
end

@testset "dates" begin
    @test parse_date("Tue, 10 Jun 2003 04:00:00 GMT") == 1055217600
    @test parse_date("10 Jun 2003 04:00:00 GMT") == 1055217600
    @test parse_date("Tue, 10 Jun 03 04:00 +0000") == 1055217600
    @test parse_date("Mon, 09 Jun 2003 23:00:00 EST") == 1055217600
    @test parse_date("Tue, 10 June 2003 06:00:00 +0200") == 1055217600
    @test parse_date("2003-06-10T04:00:00Z") == 1055217600
    @test parse_date("2003-06-10T06:00:00.5+02:00") == 1055217600
    @test parse_date("2003-06-10") == 1055203200
    @test parse_date("") == 0
    @test parse_date("yesterday") == 0
    @test parse_date("Tue, 31 Feb 2003 04:00:00 GMT") == 0
end

@testset "html_to_text" begin
    @test html_to_text("<p>a</p><p>b</p>") == "a\n\nb"
    @test html_to_text("x &lt;b&gt; y") == "x <b> y"            # escaped markup stays text
    @test html_to_text("<script>var a = '<p>';</script>ok") == "ok"
    @test html_to_text("a<br>b<br/>c") == "a\nb\nc"
    @test html_to_text("&eacute;&#233;&#xE9; &unknown; &#0;") == "ééé &unknown; �"
    @test html_to_text("  lots \t of   space  ") == "lots of space"
    @test html_to_text("<!-- note --><a href=\"x\">link</a>") == "link"
end

@testset "chunked delivery gives what one-shot gives" begin
    for n in ("rss.xml", "atom.xml", "atom-prefixed.xml")
        whole = fetch_feed(fixture(n))
        bytes = read(joinpath(FIX, n))
        for k in (1, 2, 3, 5, 64)
            @test same_items(parse_feed(bytes; chunk = k), whole)
        end
        @test same_items(fetch_feed(http(n)), whole)
        @test same_items(fetch_feed(http(n; chunk = 3, delay = 1)), whole)
    end
    big1 = parse_feed(BIG)
    @test length(big1.items) == 400
    @test big1.items[400].title == "Item 400: naïve café 日本 🎉 & more"
    @test same_items(fetch_feed(http("big.xml")), big1)
    @test same_items(fetch_feed(http("big.xml"; chunk = 7)), big1)

    # Over the wire, a few bytes at a time: the boundaries really do land
    # inside tags, entities and UTF-8 sequences.
    f, s = fetch_feed(http("rss.xml"; chunk = 3, delay = 1); trace = true, stats = true)
    @test same_items(f, fetch_feed(fixture("rss.xml")))
    @test s.chunks > 100
    k = boundary_kinds(read(joinpath(FIX, "rss.xml")), s.boundaries)
    @info "rss.xml in 3-byte writes: $(s.chunks) write callbacks; boundaries inside a tag $(k.tag), an entity $(k.entity), a UTF-8 sequence $(k.utf8)"
    @test k.tag > 10 && k.entity > 0 && k.utf8 > 0
end

@testset "an exception in an expat callback comes back as itself" begin
    boom = Boom(2)
    seen = Ref(0)
    sink = it -> (seen[] += 1; seen[] == 2 && throw(boom); nothing)
    for url in (fixture("rss.xml"), http("rss.xml"), http("big.xml"; chunk = 5))
        seen[] = 0
        st = Stream(sink; url)
        code = transfer!(st, url)
        @test code == C.CURLE_WRITE_ERROR                       # the write callback returned short
        @test st.err === boom                                    # caught, not unwound through C
        @test X.XML_GetErrorCode(st.parser) == X.XML_ERROR_ABORTED   # XML_StopParser took
        @test seen[] == 2                                        # no item after the stop
        @test_throws Boom check(st)
        free!(st)

        seen[] = 0
        err = try
            fetch_feed(url; sink)
            nothing
        catch e
            e
        end
        @test err === boom
    end
    # Thrown in the write callback itself (not in expat): FeedTooLarge.
    st = Stream(FeedReader.Item[]; url = http("big.xml"), max_bytes = 1000)
    @test transfer!(st, http("big.xml")) == C.CURLE_WRITE_ERROR
    @test st.err isa FeedTooLarge
    free!(st)
    @test_throws FeedTooLarge fetch_feed(http("big.xml"); max_bytes = 1000)
end

@testset "malformed XML: expat's error code and line" begin
    for url in (fixture("malformed.xml"), http("malformed.xml"; chunk = 4, delay = 1))
        got = FeedReader.Item[]
        e = try
            fetch_feed(url; sink = it -> push!(got, it))
            nothing
        catch err
            err
        end
        @test e isa FeedParseError
        @test e.code == Integer(X.XML_ERROR_TAG_MISMATCH)
        @test e.message == "mismatched tag"
        @test (e.line, e.column) == (9, 21)
        @test length(got) == 1 && got[1].title == "Fine"         # streamed before the error
    end
    # Cut short: only the final XML_Parse(isFinal = 1) can tell.
    p = joinpath(mktempdir(), "cut.xml")
    write(p, first(read(joinpath(FIX, "rss.xml"), String), 900))
    e = try
        fetch_feed(fileurl(p)); nothing
    catch err
        err
    end
    @test e isa FeedParseError
    @test e.message in ("unclosed token", "no element found")
    @test_throws FeedFormatError fetch_feed(fixture("notfeed.xml"))
end

@testset "transfer errors" begin
    e = try
        fetch_feed(http("missing.xml")); nothing
    catch err
        err
    end
    @test e isa FetchError
    @test e.code == Integer(C.CURLE_HTTP_RETURNED_ERROR) && e.http_status == 404
    e = try
        fetch_feed(fixture("nope.xml")); nothing
    catch err
        err
    end
    @test e isa FetchError && e.code == 37                     # CURLE_FILE_COULDNT_READ_FILE
end

@testset "several at once (curl multi)" begin
    rs = fetch_feeds([http("rss.xml"; chunk = 16, delay = 1), http("atom.xml"), http("missing.xml"),
                      http("malformed.xml"), fixture("big.xml"), http("big.xml"; chunk = 64)])
    @test rs[1] isa Feed && length(rs[1].items) == 4
    @test rs[2] isa Feed && rs[2].format === :atom
    @test rs[3] isa FetchError
    @test rs[4] isa FeedParseError
    @test rs[5] isa FetchError                                  # no big.xml among the fixtures
    @test rs[6] isa Feed && length(rs[6].items) == 400
end

@testset "store: dedupe, read state, persistence" begin
    dir = mktempdir()
    path = joinpath(dir, "feeds.db")
    live = joinpath(dir, "live.xml")                            # a feed that changes under us
    cp(joinpath(FIX, "rss.xml"), live)
    db = open_db(path)
    id = subscribe!(db, fileurl(live))
    @test subscribe!(db, fileurl(live)) == id                   # same URL, same feed
    @test refresh!(db, id) == (new = 4, total = 4)
    @test refresh!(db, id) == (new = 0, total = 4)              # re-fetch: no duplicates
    its = items(db, id)
    @test [i.key for i in its] == ["https://example.org/posts/3", "https://example.org/posts/2",
                                   "post-1", "https://example.org/posts/4"]   # newest first, undated last
    p1 = its[findfirst(i -> i.key == "post-1", its)]
    p3 = its[findfirst(i -> i.key == "https://example.org/posts/3", its)]
    mark_read!(db, p1.id); mark_read!(db, p3.id)
    @test only(feeds(db)).unread == 2

    cp(joinpath(FIX, "rss-update.xml"), live; force = true)    # a day later
    @test refresh!(db, id) == (new = 1, total = 5)              # post-5 new, posts/2 kept
    its = items(db, id)
    p1b = its[findfirst(i -> i.key == "post-1", its)]
    @test p1b.id == p1.id && p1b.read                           # same row, still read
    @test p1b.title == "First post: naïve café (updated)" && p1b.summary == "Edited."
    @test items(db, id)[1].key == "post-5"
    @test length(items(db, id; unread_only = true)) == 3
    close(db)

    db = open_db(path)                                          # the next run
    f = only(feeds(db))
    @test (f.title, f.unread, f.total) == ("Café & Bücher — ein Testfeed", 3, 5)
    @test f.fetched > 0 && f.error == ""
    @test items(db, id)[findfirst(i -> i.key == "post-1", items(db, id))].read

    bad = subscribe!(db, http("missing.xml"))
    atom = subscribe!(db, http("atom.xml"))
    rs = refresh_all!(db)
    @test count(r -> r.error === nothing, rs) == 2
    @test only(filter(r -> r.id == bad, rs)).error isa FetchError
    fi = Dict(f.id => f for f in feeds(db))
    @test occursin("404", fi[bad].error)
    @test fi[atom].total == 3 && fi[atom].format == "atom"
    mark_all_read!(db, atom)
    @test Dict(f.id => f for f in feeds(db))[atom].unread == 0
    unsubscribe!(db, id)
    @test isempty(items(db, id))
    @test length(feeds(db)) == 2
    close(db)
end

@testset "allocation in the callbacks, per chunk" begin
    # Each fetch runs once to compile, then again measured.
    measure(url) = (fetch_feed(url); last(fetch_feed(url; measure = true, stats = true)))
    steady = measure(http("steady.xml"; chunk = 512, delay = 1))
    big    = measure(http("big.xml"; chunk = 512, delay = 1))
    big16k = measure(fileurl(joinpath(SRV_DIR, "big.xml")))
    payload = sum(it -> sum(sizeof, (it.key, it.guid, it.title, it.link, it.date, it.author, it.summary)),
                  parse_feed(BIG).items)
    for (name, s) in (("steady.xml, 512-byte writes", steady), ("big.xml, 512-byte writes", big),
                      ("big.xml, file:// (16 KiB chunks)", big16k))
        @info "$name: $(s.chunks) chunks, $(s.events) expat events, $(s.items) items, " *
              "$(s.alloc) bytes allocated in the callbacks = $(round(s.alloc_per_chunk; digits = 1)) per chunk " *
              "(worst chunk $(s.alloc_max))"
    end
    @info "big.xml: $(big.alloc ÷ big.items) bytes allocated per item; the item strings themselves are $(payload ÷ 400) bytes"
    # The padding chunks of steady.xml run thousands of start/text/end callbacks
    # and allocate nothing; what is allocated at all is the one item and the
    # channel title.
    @test steady.chunks > 300
    @test steady.events > 9000
    @test steady.alloc < 2048
end

@testset "window" begin
    if !haskey(ENV, "DISPLAY")
        @info "no DISPLAY — skipping the window test"
    else
        dir = mktempdir()
        db = open_db(joinpath(dir, "feeds.db"))
        id = subscribe!(db, fixture("rss.xml"))
        refresh!(db, id)
        atom = subscribe!(db, http("atom.xml"))              # never fetched: the window's loop does it
        first_item = items(db, id)[1]
        @test !first_item.read
        shot = joinpath(dir, "window.ppm")
        r = FeedReader.run(; db, visible = false, frames = 30, refresh = true, feed = id,
                           item = first_item.id, screenshot = shot, width = 1200, height = 760)
        @test r.frames == 30
        fa = only(filter(f -> f.id == atom, feeds(db)))
        @test fa.total == 3 && fa.error == ""                    # curl multi, polled once a frame
        @test r.feeds == 2 && r.items == 4 && r.selected == first_item.id
        @test r.vertices > 1000
        @test r.nonbg_pixels > 20_000                            # the GPU drew it, not just imgui
        @test isfile(shot) && filesize(shot) == 1200 * 760 * 3 + length("P6\n1200 760\n255\n")
        @test items(db, id)[1].read                              # selecting an item reads it
        close(db)
    end
end

end

close(SERVER.in)
wait(SERVER)
