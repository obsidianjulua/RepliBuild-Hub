# FeedReader

An RSS 2.0 / Atom 1.0 feed reader on four of the Hub's generated wrappers.
**curl** downloads, **expat** parses, **sqlite** stores, and **Dear ImGui**
(on its own GLFW + OpenGL3 backends) draws the window. Feeds and items persist
across runs, deduplicated by guid/id (else link), with read/unread state.

```sh
examples/FeedReader/vendor.sh                      # once, and after rebuilding any of the five
examples/FeedReader/feedreader                     # the window (detaches; log in ~/.cache/feedreader/)
examples/FeedReader/feedreader https://…/feed.xml  # subscribe first, then open
examples/FeedReader/feedreader -f                  # stay attached to the terminal
```

From Julia, with no window:

```julia
using FeedReader
db = open_db()                          # ~/.local/share/feedreader/feeds.db ($FEEDREADER_DB overrides)
id = subscribe!(db, "https://julialang.org/feed.xml")
refresh!(db, id)                        # (new = …, total = …)
refresh_all!(db)                        # every feed at once, on one curl multi handle
items(db, id; unread_only = true)       # newest first
mark_read!(db, items(db, id)[1].id)
fetch_feed(url)                         # no database: a Feed with its Items
parse_feed(read("feed.xml"); chunk = 3) # from memory, through the same callback
FeedReader.run()                        # the window
```

In the window, j and k move through the items and r refreshes every feed.
Selecting an item marks it read. A feed whose last refresh failed shows "!"
with the error in its tooltip. Links open through `xdg-open` (http and https
only). The window refreshes every feed when it opens, then every 30 minutes.

## The callback chain

This is what the example is for. Two C libraries call into Julia, one nested
inside the other, once for every chunk that arrives:

```
curl_easy_perform  (fetch_feed)   or   curl_multi_perform  (the window, once a frame)
 └─ _on_chunk(ptr, size, nmemb, ::Stream)          CURLOPT_WRITEFUNCTION
      └─ XML_Parse(parser, ptr, n, isFinal = 0)
           ├─ _on_start(::Stream, name, atts)      XML_SetElementHandler
           ├─ _on_text(::Stream, s, len)           XML_SetCharacterDataHandler
           └─ _on_end(::Stream, name)              → emit!(sink, item)
```

Nothing holds the whole document. An item is assembled from the events as they
arrive and handed to its sink when its end tag is seen. With malformed XML,
the items before the error have already been delivered.

- **Type-stable.** One `Stream{S}` is the user data of both libraries:
  `CURLOPT_WRITEDATA` and `XML_SetUserData` get the same `pointer_from_objref`.
  Every `@cfunction` declares that argument as `Ref{Stream{S}}`. So each
  callback is compiled once per sink type and receives the object itself.
  There are no closures (the `$f` form), no `Any` hops, and no dynamic
  dispatch per event. Element names are matched in place on expat's C string
  (FNV hash plus `memcmp`) without building a `String`.
- **Exceptions never unwind through C.** Every callback catches and records
  the first exception and its backtrace. An expat callback then calls
  `XML_StopParser(parser, XML_FALSE)`, so `XML_Parse` returns
  `XML_ERROR_ABORTED`. The curl write callback returns 0, a short count, so
  curl fails the transfer with `CURLE_WRITE_ERROR`. Once Julia is back from
  curl, `check` throws the recorded exception itself (`err === boom` in the
  tests), not a wrapper around it. Expat's documentation says some events may
  still follow a stop, so every callback returns at once when an exception is
  already recorded.
- **Chunk boundaries fall anywhere.** expat holds back an unfinished tag,
  entity or UTF-8 sequence itself, but character data still reaches Julia in
  pieces: at every chunk boundary, entity and CDATA edge. `_on_text` appends
  raw bytes to one buffer, which keeps its capacity, and the text is decoded
  once, at the element's end tag.
- **Namespaces by URI.** The parser runs with namespace processing on, so
  `<a:entry xmlns:a="http://www.w3.org/2005/Atom">` is an Atom entry, a bare
  `<title>` inside an Atom `<feed>` is not its title, and `<media:title>`
  doesn't overwrite an item's title.

## What was measured

All offline: fixtures over `file://`, and a local HTTP server (`test/server.jl`)
that can send a body a few bytes at a time with Nagle off and a flush per
write.

**Boundaries really land mid-token.** `rss.xml` (2.4 KB) sent in 3-byte writes
reached the write callback as 690 chunks. Of their starts, 295 fell inside a
tag, 32 inside an entity reference and 21 inside a UTF-8 sequence. All
fixtures, and a generated 400-item feed, parse to identical `Feed`s however
they arrive. That covers one shot over `file://` and over HTTP, 3-byte HTTP
writes, and `parse_feed` at 1, 2, 3, 5 and 64 bytes per call.

**Allocation in the callbacks, per chunk** (`fetch_feed(url; measure = true)`,
`Base.gc_bytes` around each write callback; second run, so nothing compiles):

| Document | Chunks | expat events | Items | Bytes in callbacks | Per chunk | Worst chunk |
|---|---:|---:|---:|---:|---:|---:|
| steady.xml (165 KB of ignored elements, 1 item), 512-byte writes | 370 | 18,241 | 1 | 448 | 1.2 | 352 |
| big.xml (400 items), 512-byte writes | 287 | 9,368 | 400 | 1,505,528 | 5,246 | 37,928 |
| big.xml, `file://` (16 KiB chunks) | 9 | 9,221 | 400 | 1,505,528 | 167,281 | 197,960 |

- **The chain itself allocates nothing per chunk.** In `steady.xml`, 18,241
  start/text/end callbacks across 370 chunks allocated nothing. The 448 bytes
  are the channel title and the one item, all in one chunk.
- **The cost is per item, not per chunk.** `big.xml` allocates exactly the same
  1,505,528 bytes delivered in 287 chunks or in 9. That is 3,763 bytes per
  item, of which the item's own strings are about 170. The rest is the work of
  making an item: `html_to_text` on the summary (1,712 bytes for this one: five
  regex passes and a line squash), `parse_date` (1,024: a regex match and a
  `DateTime`), and squashing whitespace in the title (224).
- The extra 147 expat events in the 287-chunk run are character data split at
  chunk boundaries: the pieces `_on_text` has to put back together.

**Tests:** 160 pass in about 14 s (`Pkg.test()`, about 35 s with
precompilation and the server process). The window test draws 30 frames in a
hidden window. During those frames the window's own loop fetches one feed over
HTTP. The test reads the framebuffer back (20,000+ non-background pixels) and
checks that selecting an item stored it as read.

## Layout

```
FeedReader/
├── vendor.sh          # copies the five wrappers into lib/
├── feedreader         # launcher (detaches; log in ~/.cache/feedreader/)
├── lib/               # generated wrappers + .so files, never edited (gitignored)
│   ├── curl/  expat/  sqlite/        # sqlite with its Tier-1 slices/
│   └── gui/           # Imgui.jl + Glfw.jl side by side: ONE libglfw.so
├── src/
│   ├── FeedReader.jl  # module: loads lib/, exports
│   ├── feed.jl        # Item, Feed, the element table, dates, HTML to text
│   ├── stream.jl      # the parser state and every C callback
│   ├── fetch.jl       # curl: fetch_feed (easy), Fetcher / fetch_feeds (multi)
│   ├── store.jl       # sqlite: feeds, items, read state; refresh!, refresh_all!
│   └── gui.jl         # the window
└── test/
    ├── runtests.jl    # julia --project=examples/FeedReader -e 'using Pkg; Pkg.test()'
    ├── server.jl      # the chunking HTTP server (its own process)
    └── fixtures/      # RSS, Atom, prefixed Atom, malformed, not-a-feed, an update
```

## How the pieces meet

**Two ways to drive curl.** `fetch_feed` blocks in `curl_easy_perform`. The
window can't block, so refreshes go on a multi handle (`Fetcher`).
`curl_multi_perform` runs once a frame, and whatever data has arrived goes
through the same write → expat → Julia chain on the render thread, between
two frames. No threads are involved. This curl resolves names on its own
thread (`USE_RESOLV_THREADED` in `packages/curl/config`), so DNS doesn't stall
a frame either. When nothing is in flight, the loop sleeps in
`glfwWaitEventsTimeout` instead of redrawing an unchanged window.

**One GLFW.** `lib/gui/` holds Imgui.jl and Glfw.jl side by side. Glfw.jl opens
the `libglfw.so` next to itself, and libimgui.so's RUNPATH starts with
`$ORIGIN`, so the window created here is one imgui's GLFW backend knows.
`vendor.sh` checks this with `ldd`. GLFW is forced to X11, so the window needs
`DISPLAY` (`:1`, Xwayland, here).

**sqlite.** Items are unique on `(feed_id, key)`. A refresh upserts: title,
link, date and summary follow the feed, while `read` and `first_seen` stay as
they were. Items the feed has dropped stay in the database. Statements are
prepared once per connection and text is bound `SQLITE_TRANSIENT`.

**Feed text never reaches a printf.** Titles and summaries go through
`TextUnformatted`, so a `%` in a title is just a percent sign. Selectable
labels are only counts and dates, so a `##` in a title can't cut a label.

## Things found on the way

- **The generated Curl.jl defined `Curl_ssl()` twice** (RepliBuild 4.5.0, Nov 14).
  libcurl has both `struct Curl_ssl` and a global `const struct Curl_ssl *Curl_ssl`.
  C keeps those names apart, Julia doesn't, and the global's accessor got the
  record's zero-initializer signature. An `include` overwrites it silently, but
  a precompiled package, which FeedReader is, refuses to load. Reported as
  [`packages/curl/GENERATOR-global-shadows-record-ctor.md`](../../packages/curl/GENERATOR-global-shadows-record-ctor.md).
  It's fixed in the engine at de71aba (PR #131), and curl was rewrapped (wrap
  only, same build) under 4.6.0. The accessor is now `Curl_ssl_()`, and
  `Curl_ssl()` is the zeroed record again. The other four wrappers had no
  overwrite (checked with `--warn-overwrite=yes`).
- **`\x{a0}` in a Julia regex is not U+00A0.** Julia compiles every `Regex` with
  `PCRE2_ALT_BSUX`, where `\x{a0}` is the literal text `x{a0}`. In a character
  class that matched the letters x, a, 0 and both braces, and "text" came out
  as "te t". `\xa0` and ` ` do work. `feed.jl` puts the characters in
  directly.
- **The test server has to be its own process.** `curl_easy_perform` blocks the
  thread that calls it, so a server task in the test process would never get
  to answer.
- **Emoji draw as �.** CJK, Greek and symbols draw: `gui.jl` asks fontconfig
  for a font covering ✓, → and 日, and merges each behind the main font. The
  only emoji font here is Noto Color Emoji, which is bitmaps only, and
  LlamaChat found that imgui's loader can't use it. An outline emoji font
  (Twemoji COLR) would fix this.
- **Staleness warnings.** The expat, sqlite and glfw wrappers were generated by
  RepliBuild 4.5.0 and warn under 4.6.0. curl and imgui are 4.6.0. Everything
  here passes with them as they are.
- Only RSS 2.0 and Atom 1.0 are recognised. RSS 1.0 (RDF) and feeds in an
  encoding expat doesn't know (windows-1252, say) are rejected, as a
  `FeedFormatError` and a `FeedParseError` respectively.
