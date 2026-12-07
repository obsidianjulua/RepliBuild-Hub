"""
    FeedReader

An RSS 2.0 / Atom 1.0 feed reader on four of the Hub's generated wrappers:
curl downloads, expat parses, sqlite stores, Dear ImGui (on GLFW + OpenGL3)
draws the window.

```julia
using FeedReader
db = open_db()                                  # ~/.local/share/feedreader/feeds.db
id = subscribe!(db, "https://julialang.org/feed.xml")
refresh!(db, id)                                # (new = …, total = …)
items(db, id)                                   # newest first
FeedReader.run()                                # the window
fetch_feed(url)                                 # no database: just the Feed
```

The point of it is the callback chain (`stream.jl`): curl's write callback
feeds each chunk straight into expat, and expat calls back into Julia for each
element from inside that call — see that file's header.

Layers:
- `lib/` — the generated wrappers, copied in by `vendor.sh`. Never edited.
- `feed.jl` — `Item`, `Feed`, the element table, dates, HTML to text.
- `stream.jl` — the parser state and every C callback (curl's and expat's).
- `fetch.jl` — curl: blocking `fetch_feed`, non-blocking `Fetcher` (multi).
- `store.jl` — sqlite: feeds, items, read state; `refresh!`, `refresh_all!`.
- `gui.jl` — the window. Only `run` touches GLFW, OpenGL or imgui.
"""
module FeedReader

using Dates
using Libdl
using RepliBuild   # the generated wrappers dispatch through its JIT

const _LIB = joinpath(@__DIR__, "..", "lib")
for (dir, file) in (("curl", "Curl.jl"), ("expat", "Expat.jl"), ("sqlite", "Sqlite.jl"),
                    ("gui", "Imgui.jl"), ("gui", "Glfw.jl"))
    isfile(joinpath(_LIB, dir, file)) ||
        error("FeedReader: lib/$dir/$file is missing — run examples/FeedReader/vendor.sh")
end

include(joinpath(_LIB, "curl", "Curl.jl"))
include(joinpath(_LIB, "expat", "Expat.jl"))
include(joinpath(_LIB, "sqlite", "Sqlite.jl"))
include(joinpath(_LIB, "gui", "Imgui.jl"))
include(joinpath(_LIB, "gui", "Glfw.jl"))
import .Curl as C              # never `using` a generated wrapper: thousands of names
import .Expat as X
import .Sqlite as Q
import .Imgui as G
import .Glfw as W

include("feed.jl")
include("stream.jl")
include("fetch.jl")
include("store.jl")
include("gui.jl")

function __init__()
    # Once per process, before any handle; CURL_GLOBAL_DEFAULT (SSL | WIN32).
    C.curl_global_init(3) == C.CURLE_OK || @warn "FeedReader: curl_global_init failed"
end

# `run` is not exported: it would shadow Base.run for anyone who says `using FeedReader`.
export Item, Feed, FetchError, FeedParseError, FeedFormatError, FeedTooLarge,
       fetch_feed, fetch_feeds, parse_feed, html_to_text, parse_date,
       Db, FeedInfo, StoredItem, open_db, default_db_path, subscribe!, unsubscribe!,
       feeds, items, mark_read!, mark_all_read!, store!, refresh!, refresh_all!, unread_count

end
