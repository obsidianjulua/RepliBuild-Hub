# The sqlite store: feeds and their items, deduplicated on (feed, key), read
# state kept across refreshes and across runs. The only file that calls sqlite.

const SQLITE_OK   = Q.SQLITE_OK()
const SQLITE_ROW  = Q.SQLITE_ROW()
const SQLITE_DONE = Q.SQLITE_DONE()

const _SCHEMA = """
PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;
CREATE TABLE IF NOT EXISTS feeds(
    id          INTEGER PRIMARY KEY,
    url         TEXT    NOT NULL UNIQUE,
    title       TEXT    NOT NULL DEFAULT '',
    link        TEXT    NOT NULL DEFAULT '',
    description TEXT    NOT NULL DEFAULT '',
    format      TEXT    NOT NULL DEFAULT '',
    added       INTEGER NOT NULL,
    fetched     INTEGER NOT NULL DEFAULT 0,
    error       TEXT    NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS items(
    id         INTEGER PRIMARY KEY,
    feed_id    INTEGER NOT NULL REFERENCES feeds(id) ON DELETE CASCADE,
    key        TEXT    NOT NULL,
    guid       TEXT    NOT NULL DEFAULT '',
    title      TEXT    NOT NULL DEFAULT '',
    link       TEXT    NOT NULL DEFAULT '',
    date       TEXT    NOT NULL DEFAULT '',
    published  INTEGER NOT NULL DEFAULT 0,
    author     TEXT    NOT NULL DEFAULT '',
    summary    TEXT    NOT NULL DEFAULT '',
    first_seen INTEGER NOT NULL,
    read       INTEGER NOT NULL DEFAULT 0,
    UNIQUE(feed_id, key)
);
CREATE INDEX IF NOT EXISTS items_by_feed ON items(feed_id, published DESC);
"""

"""
    default_db_path() -> String

`\$FEEDREADER_DB`, else `\$XDG_DATA_HOME/feedreader/feeds.db`
(`~/.local/share/feedreader/feeds.db`).
"""
function default_db_path()
    p = get(ENV, "FEEDREADER_DB", "")
    isempty(p) || return p
    base = get(ENV, "XDG_DATA_HOME", "")
    isempty(base) && (base = joinpath(homedir(), ".local", "share"))
    return joinpath(base, "feedreader", "feeds.db")
end

mutable struct Db
    h::Ptr{Q.sqlite3}
    path::String
    stmts::Dict{String,Ptr{Q.sqlite3_stmt}}
end

_sqlerr(db::Db, what) = error("sqlite: $what: $(something(Q.sqlite3_errmsg(db.h), "?"))")

"""
    open_db(path = default_db_path()) -> Db

Open (creating if needed) the feed database. `":memory:"` works too.
"""
function open_db(path::AbstractString = default_db_path())
    path = String(path)
    path == ":memory:" || mkpath(dirname(abspath(path)))
    ref = Ref{Ptr{Q.sqlite3}}(C_NULL)
    rc = Q.sqlite3_open_v2(path, ref, Q.SQLITE_OPEN_READWRITE() | Q.SQLITE_OPEN_CREATE(), C_NULL)
    db = Db(ref[], path, Dict{String,Ptr{Q.sqlite3_stmt}}())
    if rc != SQLITE_OK
        msg = ref[] == C_NULL ? "out of memory" : something(Q.sqlite3_errmsg(ref[]), "?")
        ref[] == C_NULL || Q.sqlite3_close_v2(ref[])
        error("sqlite: cannot open $path: $msg")
    end
    finalizer(close, db)
    exec!(db, _SCHEMA)
    return db
end

function Base.close(db::Db)
    db.h == C_NULL && return
    for s in values(db.stmts)
        Q.sqlite3_finalize(s)
    end
    empty!(db.stmts)
    Q.sqlite3_close_v2(db.h)
    db.h = C_NULL
    return
end

Base.isopen(db::Db) = db.h != C_NULL
Base.show(io::IO, db::Db) = print(io, "FeedReader.Db(", repr(db.path), isopen(db) ? "" : ", closed", ")")

"""Run SQL that returns no rows (several statements allowed)."""
function exec!(db::Db, sql::AbstractString)
    Q.sqlite3_exec(db.h, String(sql), C_NULL, C_NULL, C_NULL) == SQLITE_OK || _sqlerr(db, sql)
    return nothing
end

# Prepared once per distinct SQL text, kept for the life of the connection.
function _stmt(db::Db, sql::String)
    get!(db.stmts, sql) do
        ref = Ref{Ptr{Q.sqlite3_stmt}}(C_NULL)
        Q.sqlite3_prepare_v2(db.h, sql, sizeof(sql), ref, C_NULL) == SQLITE_OK || _sqlerr(db, sql)
        ref[]
    end
end

_bind!(s, i, x::Integer) = Q.sqlite3_bind_int64(s, i, Int64(x))
_bind!(s, i, x::Bool) = Q.sqlite3_bind_int64(s, i, Int64(x))
_bind!(s, i, ::Nothing) = Q.sqlite3_bind_null(s, i)
function _bind!(s, i, x::AbstractString)
    x = String(x)
    # SQLITE_TRANSIENT: sqlite copies the bytes before this returns.
    return GC.@preserve x Q.sqlite3_bind_text(s, i, pointer(x), sizeof(x), Q.SQLITE_TRANSIENT())
end

function _col_text(s, i)
    p = Q.sqlite3_column_text(s, i)          # before column_bytes, as sqlite documents
    p == C_NULL && return ""
    return unsafe_string(Ptr{UInt8}(p), Q.sqlite3_column_bytes(s, i))
end
_col_int(s, i) = Int(Q.sqlite3_column_int64(s, i))

"""
    query(f, db, sql, args...)

Bind `args` to `?` placeholders, step, and call `f(stmt)` for each row.
"""
function query(f, db::Db, sql::String, args...)
    s = _stmt(db, sql)
    try
        for (i, a) in enumerate(args)
            _bind!(s, i, a) == SQLITE_OK || _sqlerr(db, "bind $i of $sql")
        end
        while true
            rc = Q.sqlite3_step(s)
            rc == SQLITE_DONE && break
            rc == SQLITE_ROW || _sqlerr(db, sql)
            f(s)
        end
    finally
        Q.sqlite3_reset(s)
        Q.sqlite3_clear_bindings(s)
    end
    return nothing
end
run!(db::Db, sql::String, args...) = query(_ -> nothing, db, sql, args...)

function scalar(db::Db, sql::String, args...)
    v = 0
    query(s -> (v = _col_int(s, 0)), db, sql, args...)
    return v
end

function transaction(f, db::Db)
    exec!(db, "BEGIN")
    try
        r = f()
        exec!(db, "COMMIT")
        return r
    catch
        exec!(db, "ROLLBACK")
        rethrow()
    end
end

# ── rows ────────────────────────────────────────────────────────────────────

"""A subscribed feed, with its unread and total item counts."""
struct FeedInfo
    id::Int
    url::String
    title::String
    link::String
    format::String
    fetched::Int               # Unix seconds of the last successful refresh, 0 never
    error::String              # what the last refresh failed with, "" when it did not
    unread::Int
    total::Int
end
display_title(f::FeedInfo) = isempty(f.title) ? f.url : f.title

"""An item as stored: its row id, its feed, and whether it has been read."""
struct StoredItem
    id::Int
    feed_id::Int
    key::String
    guid::String
    title::String
    link::String
    date::String
    published::Int
    author::String
    summary::String
    read::Bool
end
with_read(it::StoredItem, r::Bool) =
    StoredItem(it.id, it.feed_id, it.key, it.guid, it.title, it.link, it.date, it.published,
               it.author, it.summary, r)

# ── feeds ───────────────────────────────────────────────────────────────────

"""
    subscribe!(db, url) -> Int

Add a feed (nothing to download yet; `refresh!` does that). Returns its id, the
existing one if the URL is already there.
"""
function subscribe!(db::Db, url::AbstractString)
    url = String(strip(url))
    isempty(url) && throw(ArgumentError("empty feed URL"))
    run!(db, "INSERT INTO feeds(url, added) VALUES(?, ?) ON CONFLICT(url) DO NOTHING", url, round(Int, time()))
    return scalar(db, "SELECT id FROM feeds WHERE url = ?", url)
end

"""Remove a feed and all of its items."""
function unsubscribe!(db::Db, id::Integer)
    transaction(db) do
        run!(db, "DELETE FROM items WHERE feed_id = ?", id)
        run!(db, "DELETE FROM feeds WHERE id = ?", id)
    end
    return nothing
end

const _FEEDS_SQL = """
SELECT f.id, f.url, f.title, f.link, f.format, f.fetched, f.error,
       COALESCE(SUM(i.read = 0), 0), COUNT(i.id)
FROM feeds f LEFT JOIN items i ON i.feed_id = f.id
GROUP BY f.id
ORDER BY lower(CASE WHEN f.title = '' THEN f.url ELSE f.title END), f.id
"""

"""All subscribed feeds, by title."""
function feeds(db::Db)
    out = FeedInfo[]
    query(db, _FEEDS_SQL) do s
        push!(out, FeedInfo(_col_int(s, 0), _col_text(s, 1), _col_text(s, 2), _col_text(s, 3),
                            _col_text(s, 4), _col_int(s, 5), _col_text(s, 6),
                            _col_int(s, 7), _col_int(s, 8)))
    end
    return out
end

feed_url(db::Db, id::Integer) = (u = ""; query(s -> (u = _col_text(s, 0)), db, "SELECT url FROM feeds WHERE id = ?", id); u)

const _ITEM_COLS = "id, feed_id, key, guid, title, link, date, published, author, summary, read"

"""
    items(db, feed_id = nothing; unread_only = false) -> Vector{StoredItem}

A feed's items, newest first (undated ones last, in document order); every
feed's when `feed_id` is `nothing`.
"""
function items(db::Db, feed_id::Union{Nothing,Integer} = nothing; unread_only::Bool = false)
    where_ = feed_id === nothing ? "WHERE 1" : "WHERE feed_id = ?"
    unread_only && (where_ *= " AND read = 0")
    sql = "SELECT $_ITEM_COLS FROM items $where_ ORDER BY published DESC, id ASC"
    out = StoredItem[]
    args = feed_id === nothing ? () : (feed_id,)
    query(db, sql, args...) do s
        push!(out, StoredItem(_col_int(s, 0), _col_int(s, 1), _col_text(s, 2), _col_text(s, 3),
                              _col_text(s, 4), _col_text(s, 5), _col_text(s, 6), _col_int(s, 7),
                              _col_text(s, 8), _col_text(s, 9), _col_int(s, 10) != 0))
    end
    return out
end

unread_count(db::Db) = scalar(db, "SELECT COUNT(*) FROM items WHERE read = 0")

"""Mark one item read (or unread)."""
mark_read!(db::Db, item_id::Integer, read::Bool = true) =
    run!(db, "UPDATE items SET read = ? WHERE id = ?", read, item_id)

"""Mark every item of a feed read (every feed's when `feed_id` is `nothing`)."""
mark_all_read!(db::Db, feed_id::Union{Nothing,Integer} = nothing) =
    feed_id === nothing ? run!(db, "UPDATE items SET read = 1 WHERE read = 0") :
                          run!(db, "UPDATE items SET read = 1 WHERE feed_id = ? AND read = 0", feed_id)

const _UPSERT = """
INSERT INTO items(feed_id, key, guid, title, link, date, published, author, summary, first_seen)
VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(feed_id, key) DO UPDATE SET
    guid = excluded.guid, title = excluded.title, link = excluded.link, date = excluded.date,
    published = excluded.published, author = excluded.author, summary = excluded.summary
"""

"""
    store!(db, feed_id, feed) -> (new = n, total = m)

Save a fetched feed: its title and link on the feed row, each item inserted or
updated in place by its key. An item already stored keeps its read state; one
the feed has dropped stays in the database. `new` counts items not seen before.
"""
function store!(db::Db, feed_id::Integer, feed::Feed; now::Integer = round(Int, time()))
    return transaction(db) do
        before = scalar(db, "SELECT COUNT(*) FROM items WHERE feed_id = ?", feed_id)
        run!(db, "UPDATE feeds SET title = ?, link = ?, description = ?, format = ?, fetched = ?, error = '' WHERE id = ?",
             feed.title, feed.link, feed.description, String(feed.format), now, feed_id)
        for it in feed.items
            run!(db, _UPSERT, feed_id, it.key, it.guid, it.title, it.link, it.date, it.published,
                 it.author, it.summary, now)
        end
        after = scalar(db, "SELECT COUNT(*) FROM items WHERE feed_id = ?", feed_id)
        (new = after - before, total = after)
    end
end

"""Record why a feed's refresh failed (shown next to it in the window)."""
set_error!(db::Db, feed_id::Integer, msg::AbstractString) =
    run!(db, "UPDATE feeds SET error = ? WHERE id = ?", String(msg), feed_id)

_message(e) = sprint(showerror, e)

# ── the headless reader ─────────────────────────────────────────────────────

"""
    refresh!(db, feed_id; kw...) -> (new = n, total = m)

Fetch one feed and store it. On failure the error is recorded on the feed
(`FeedInfo.error`) and rethrown.
"""
function refresh!(db::Db, feed_id::Integer; kw...)
    url = feed_url(db, feed_id)
    isempty(url) && throw(ArgumentError("no feed with id $feed_id"))
    feed = try
        fetch_feed(url; kw...)
    catch e
        e isa InterruptException || set_error!(db, feed_id, _message(e))
        rethrow()
    end
    return store!(db, feed_id, feed)
end

"""
    refresh_all!(db; kw...) -> Vector{NamedTuple}

Fetch every feed at once (curl multi) and store what came back. Never throws
for one feed's failure: each result is `(id, url, new, total, error)`, `error`
being the exception or `nothing`.
"""
function refresh_all!(db::Db; kw...)
    fs = feeds(db)
    results = fetch_feeds([f.url for f in fs]; kw...)
    out = NamedTuple{(:id, :url, :new, :total, :error),Tuple{Int,String,Int,Int,Any}}[]
    for (f, r) in zip(fs, results)
        if r isa Feed
            n = store!(db, f.id, r)
            push!(out, (id = f.id, url = f.url, new = n.new, total = n.total, error = nothing))
        else
            set_error!(db, f.id, _message(r))
            push!(out, (id = f.id, url = f.url, new = 0, total = 0, error = r))
        end
    end
    return out
end
