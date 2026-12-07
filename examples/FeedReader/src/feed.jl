# What a feed is once parsed, the element table the expat callbacks match
# against, and the text helpers (dates, HTML to plain text) the parser needs.
# Nothing here touches a C library.

"""
    Item

One entry of a feed: an RSS `<item>` or an Atom `<entry>`.

`key` is what the store deduplicates on: the guid (RSS) or id (Atom), else the
link, else the title and date together. `summary` is plain text, HTML tags
stripped and entities decoded. `published` is Unix seconds, 0 when the feed's
date did not parse (`date` keeps the text as the feed wrote it).
"""
struct Item
    key::String
    guid::String
    title::String
    link::String
    date::String
    published::Int64
    author::String
    summary::String
end

"""
    Feed

A parsed document: `format` is `:rss` (RSS 2.0) or `:atom` (Atom 1.0),
`items` in document order.
"""
struct Feed
    url::String
    format::Symbol
    title::String
    link::String
    description::String
    items::Vector{Item}
end

Base.show(io::IO, f::Feed) =
    print(io, "Feed(", f.format, ", ", repr(f.title), ", ", length(f.items), " items)")

# ── element names ───────────────────────────────────────────────────────────
#
# The parser runs with namespace processing on (XML_ParserCreateNS, separator
# ' '), so expat hands every element over as "namespace-URI localname", or just
# "localname" when it has no namespace (RSS 2.0's own elements). Matching on the
# URI, never the prefix, is what makes `<a:entry xmlns:a="…/Atom">` an Atom
# entry and keeps `<media:title>` from overwriting an item's `<title>`.

const NS_ATOM    = "http://www.w3.org/2005/Atom"
const NS_CONTENT = "http://purl.org/rss/1.0/modules/content/"
const NS_DC      = "http://purl.org/dc/elements/1.1/"
const NS_XHTML   = "http://www.w3.org/1999/xhtml"

const EL_OTHER       = 0
# RSS 2.0 (no namespace) and its two common modules
const EL_RSS         = 1
const EL_CHANNEL     = 2
const EL_ITEM        = 3
const EL_TITLE       = 4
const EL_LINK        = 5
const EL_DESCRIPTION = 6
const EL_GUID        = 7
const EL_PUBDATE     = 8
const EL_AUTHOR      = 9
const EL_ENCODED     = 10   # content:encoded
const EL_DCDATE      = 11   # dc:date
const EL_DCCREATOR   = 12   # dc:creator
# Atom 1.0
const EL_FEED        = 20
const EL_ENTRY       = 21
const EL_A_TITLE     = 22
const EL_A_LINK      = 23
const EL_A_ID        = 24
const EL_A_UPDATED   = 25
const EL_A_PUBLISHED = 26
const EL_A_SUMMARY   = 27
const EL_A_CONTENT   = 28
const EL_A_SUBTITLE  = 29
const EL_A_AUTHOR    = 30
const EL_A_NAME      = 31
# XHTML block elements inside Atom type="xhtml" text: a line break each
const EL_X_BLOCK     = 40

const _ELEMENTS = [
    "rss" => EL_RSS, "channel" => EL_CHANNEL, "item" => EL_ITEM, "title" => EL_TITLE,
    "link" => EL_LINK, "description" => EL_DESCRIPTION, "guid" => EL_GUID,
    "pubDate" => EL_PUBDATE, "author" => EL_AUTHOR,
    "$NS_CONTENT encoded" => EL_ENCODED, "$NS_DC date" => EL_DCDATE, "$NS_DC creator" => EL_DCCREATOR,
    "$NS_ATOM feed" => EL_FEED, "$NS_ATOM entry" => EL_ENTRY, "$NS_ATOM title" => EL_A_TITLE,
    "$NS_ATOM link" => EL_A_LINK, "$NS_ATOM id" => EL_A_ID, "$NS_ATOM updated" => EL_A_UPDATED,
    "$NS_ATOM published" => EL_A_PUBLISHED, "$NS_ATOM summary" => EL_A_SUMMARY,
    "$NS_ATOM content" => EL_A_CONTENT, "$NS_ATOM subtitle" => EL_A_SUBTITLE,
    "$NS_ATOM author" => EL_A_AUTHOR, "$NS_ATOM name" => EL_A_NAME,
    ("$NS_XHTML $t" => EL_X_BLOCK for t in ("p", "div", "br", "li", "h1", "h2", "h3", "h4",
                                            "h5", "h6", "tr", "blockquote", "pre", "hr"))...,
]

# FNV-1a over a NUL-terminated C string: returns (hash, length). No allocation.
@inline function _cstr_hash(p::Ptr{UInt8})
    h = 0xcbf29ce484222325
    n = 0
    while (b = unsafe_load(p, n + 1)) != 0x00
        h = (h ⊻ b) * 0x00000100000001b3
        n += 1
    end
    return h, n
end
_hash(s::String) = GC.@preserve s _cstr_hash(pointer(s))[1]

const _EL_NAME = String[first(p) for p in _ELEMENTS]
const _EL_ID   = Int[last(p) for p in _ELEMENTS]
const _EL_HASH = UInt64[_hash(s) for s in _EL_NAME]

"""
    element_id(name::Ptr{UInt8}) -> Int

The `EL_*` code of an element name as expat reports it, `EL_OTHER` for anything
the reader does not use. Called from the start/end callbacks for every element,
so it reads the C string in place: a hash, then a byte compare to confirm.
"""
function element_id(p::Ptr{UInt8})
    h, n = _cstr_hash(p)
    @inbounds for k in eachindex(_EL_HASH)
        if _EL_HASH[k] == h
            s = _EL_NAME[k]
            sizeof(s) == n &&
                GC.@preserve(s, ccall(:memcmp, Cint, (Ptr{UInt8}, Ptr{UInt8}, Csize_t), p, pointer(s), n)) == 0 &&
                return _EL_ID[k]
        end
    end
    return EL_OTHER
end

"""
    attribute(atts, name) -> Ptr{UInt8}

The value of attribute `name` in expat's NULL-terminated name/value array, or
C_NULL. Unprefixed attributes have no namespace, so their names arrive bare.
"""
function attribute(atts::Ptr{Ptr{UInt8}}, name::String)
    i = 1
    while (k = unsafe_load(atts, i)) != C_NULL
        GC.@preserve name (ccall(:strcmp, Cint, (Ptr{UInt8}, Ptr{UInt8}), k, pointer(name)) == 0) &&
            return unsafe_load(atts, i + 1)
        i += 2
    end
    return Ptr{UInt8}(C_NULL)
end

# Compare a C string with a Julia string, ASCII case-insensitively.
_attr_is(p::Ptr{UInt8}, s::String) =
    p != C_NULL && GC.@preserve(s, ccall(:strcasecmp, Cint, (Ptr{UInt8}, Ptr{UInt8}), p, pointer(s))) == 0

# ── dates ───────────────────────────────────────────────────────────────────

const _MONTHS = ("jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec")
const _ZONES = Dict("GMT" => 0, "UT" => 0, "UTC" => 0, "Z" => 0,
                    "EST" => -300, "EDT" => -240, "CST" => -360, "CDT" => -300,
                    "MST" => -420, "MDT" => -360, "PST" => -480, "PDT" => -420)
const _RFC822  = r"^\s*(?:[A-Za-z]+,?\s*)?(\d{1,2})\s+([A-Za-z]{3})[A-Za-z]*\.?\s+(\d{2,4})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?\s*([A-Za-z]{1,5}|[+-]\d{4})?"
const _RFC3339 = r"^\s*(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:[.,]\d+)?)?\s*([Zz]|[+-]\d{2}:?\d{2})?)?"

_int(s) = s === nothing ? 0 : parse(Int, s)

function _offset_minutes(z)
    z === nothing && return 0
    z = String(z)
    if z[1] in ('+', '-')
        d = filter(isdigit, z)
        length(d) == 4 || return 0
        m = parse(Int, d[1:2]) * 60 + parse(Int, d[3:4])
        return z[1] == '-' ? -m : m
    end
    return get(_ZONES, uppercase(z), 0)       # unknown names (military letters…) as UTC
end

"""
    parse_date(s) -> Int64

Unix seconds for an RSS (RFC 822: `Tue, 10 Jun 2003 04:00:00 GMT`) or Atom
(RFC 3339: `2003-12-13T18:30:02Z`) date, 0 when it is neither.
"""
function parse_date(s::AbstractString)
    isempty(s) && return Int64(0)
    m = match(_RFC3339, s)
    if m !== nothing
        y, mo, d = _int(m[1]), _int(m[2]), _int(m[3])
        H, M, S = _int(m[4]), _int(m[5]), _int(m[6])
        off = _offset_minutes(m[7])
    else
        m = match(_RFC822, s)
        m === nothing && return Int64(0)
        d = _int(m[1])
        mo = something(findfirst(==(lowercase(m[2])), _MONTHS), 0)
        y = _int(m[3])
        y < 100 && (y += y < 50 ? 2000 : 1900)
        H, M, S = _int(m[4]), _int(m[5]), _int(m[6])
        off = _offset_minutes(m[7])
    end
    dt = try
        DateTime(y, mo, d, H, M, min(S, 59))
    catch
        return Int64(0)
    end
    return round(Int64, datetime2unix(dt)) - 60off
end

# ── HTML to plain text ──────────────────────────────────────────────────────

const _ENTITIES = Dict{String,String}(
    "amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'", "nbsp" => " ",
    "hellip" => "…", "mdash" => "—", "ndash" => "–", "lsquo" => "‘", "rsquo" => "’",
    "ldquo" => "“", "rdquo" => "”", "sbquo" => "‚", "bdquo" => "„", "laquo" => "«",
    "raquo" => "»", "bull" => "•", "middot" => "·", "copy" => "©", "reg" => "®",
    "trade" => "™", "deg" => "°", "times" => "×", "divide" => "÷", "euro" => "€",
    "pound" => "£", "yen" => "¥", "cent" => "¢", "sect" => "§", "para" => "¶",
    "shy" => "", "zwj" => "", "zwnj" => "", "thinsp" => " ", "ensp" => " ", "emsp" => " ",
    "eacute" => "é", "egrave" => "è", "ecirc" => "ê", "euml" => "ë", "aacute" => "á",
    "agrave" => "à", "acirc" => "â", "auml" => "ä", "aring" => "å", "oacute" => "ó",
    "ograve" => "ò", "ocirc" => "ô", "ouml" => "ö", "oslash" => "ø", "uacute" => "ú",
    "ugrave" => "ù", "ucirc" => "û", "uuml" => "ü", "iacute" => "í", "iuml" => "ï",
    "ccedil" => "ç", "ntilde" => "ñ", "szlig" => "ß", "Eacute" => "É", "Auml" => "Ä",
    "Ouml" => "Ö", "Uuml" => "Ü", "Aring" => "Å", "Oslash" => "Ø", "Ntilde" => "Ñ",
    "Ccedil" => "Ç", "larr" => "←", "rarr" => "→", "uarr" => "↑", "darr" => "↓",
    "minus" => "−", "plusmn" => "±", "frac12" => "½", "frac14" => "¼", "frac34" => "¾",
)

function _entity(m::AbstractString)
    body = SubString(m, 2, lastindex(m) - 1)
    if startswith(body, "#")
        n = startswith(body, "#x") || startswith(body, "#X") ?
            tryparse(UInt32, SubString(body, 3); base = 16) : tryparse(UInt32, SubString(body, 2))
        n === nothing && return String(m)
        n == 0 || n > 0x10ffff || 0xd800 <= n <= 0xdfff ? "�" : string(Char(n))
    else
        get(_ENTITIES, body, String(m))
    end
end

const _RE_DROP  = r"<(script|style|head|title)\b.*?</\1\s*>"is
const _RE_NOTE  = r"<!--.*?-->"s
const _RE_LI    = r"<li\b[^>]*>"i
const _RE_BREAK = r"<(?:br|hr)\b[^>]*>|</?(?:p|div|h[1-6]|tr|blockquote|ul|ol|pre|table|section|article|header|footer|figure|figcaption|dd|dt)\b[^>]*>"i
const _RE_TAG   = r"</?[A-Za-z][^>]*>|<![^>]*>|<\?[^>]*>"
const _RE_ENT   = r"&(?:#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[A-Za-z][A-Za-z0-9]{1,15});"
# The non-breaking and thin spaces go in as the characters themselves. Julia
# compiles every Regex with PCRE2_ALT_BSUX, where `\x{a0}` is not U+00A0 but the
# literal text "x{a0}" — in a class, the letters x, a, 0 and both braces (measured:
# "text" came out "te t"). `\xa0` and ` ` would work; the characters are plainer.
const _RE_SPACE = Regex("[ \\t\\r\\f\\v    ]+")

"""
    html_to_text(s) -> String

Plain text from an HTML fragment: scripts, styles and comments dropped, block
elements turned into line breaks, list items into bullets, every other tag
removed, entities decoded (after the tags, so `&lt;b&gt;` stays the text
"<b>"), whitespace collapsed, at most one blank line in a row.
"""
function html_to_text(s::AbstractString)
    t = replace(String(s), _RE_DROP => " ", _RE_NOTE => "")
    t = replace(t, _RE_LI => "\n• ", _RE_BREAK => "\n")
    t = replace(t, _RE_TAG => "")
    t = replace(t, _RE_ENT => _entity)
    return squash_lines(t)
end

"""Whitespace runs to one space, lines trimmed, at most one blank line in a row."""
function squash_lines(t::AbstractString)
    out = IOBuffer()
    blank = 0
    started = false
    for line in eachsplit(t, '\n')
        l = strip(replace(line, _RE_SPACE => " "))
        if isempty(l)
            blank += 1
            continue
        end
        started && write(out, blank > 0 ? "\n\n" : "\n")
        write(out, l)
        started = true
        blank = 0
    end
    return String(take!(out))
end

"""One line: every whitespace run (newlines too) to a single space."""
squash(t::AbstractString) = String(strip(replace(t, r"\s+" => " ")))
