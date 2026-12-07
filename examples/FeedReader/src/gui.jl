# The window: Dear ImGui on its own GLFW + OpenGL3 backends (no raylib here),
# three panes — feeds, a feed's items, the item — over the same Db the
# headless API uses.
#
# Downloads never block a frame. Refreshes go on a curl multi handle
# (`Fetcher`), and each frame calls `poll!` once: curl_multi_perform does
# whatever I/O is ready and, for any data that arrived, runs the write → expat →
# Julia callback chain right there on the render thread. A finished feed is
# stored in sqlite and the lists reload. When nothing is in flight the loop
# sleeps in glfwWaitEventsTimeout instead of redrawing an unchanged window.
#
# ONE GLFW: lib/gui/libglfw.so is the only GLFW in the process. Glfw.jl
# resolves its library next to itself and libimgui.so's RUNPATH starts with
# $ORIGIN, so the window created here is one imgui's GLFW backend knows.

const GL = "libGL"
gl_viewport(w, h) = ccall((:glViewport, GL), Cvoid, (Cint, Cint, Cint, Cint), 0, 0, w, h)
gl_clear_color(r, g, b) = ccall((:glClearColor, GL), Cvoid, (Cfloat, Cfloat, Cfloat, Cfloat), r, g, b, 1f0)
gl_clear() = ccall((:glClear, GL), Cvoid, (Cuint,), Cuint(0x4000))       # COLOR_BUFFER_BIT
function gl_read(w, h)
    buf = Vector{UInt8}(undef, w * h * 4)
    ccall((:glFinish, GL), Cvoid, ())
    ccall((:glReadPixels, GL), Cvoid, (Cint, Cint, Cint, Cint, Cuint, Cuint, Ptr{Cvoid}),
          0, 0, w, h, Cuint(0x1908), Cuint(0x1401), buf)                  # RGBA, UNSIGNED_BYTE
    return buf
end

const _BG = (0.075f0, 0.08f0, 0.10f0)

vec2(x, y) = G.ImVec2(Cfloat(x), Cfloat(y))
vec4(r, g, b, a = 1) = G.ImVec4(Cfloat(r), Cfloat(g), Cfloat(b), Cfloat(a))
const ZERO     = Ref(vec2(0, 0))
const C_UNREAD = Ref(vec4(0.93, 0.95, 1.00))
const C_READ   = Ref(vec4(0.56, 0.58, 0.64))
const C_DIM    = Ref(vec4(0.56, 0.58, 0.64))
const C_ERR    = Ref(vec4(1.00, 0.47, 0.45))
const C_BUSY   = Ref(vec4(0.50, 0.75, 1.00))

# ── widgets, the Julia way round ────────────────────────────────────────────
# Feed text must never reach a printf-style entry point (Text, TextWrapped,
# SetTooltip): one `%` in a title would read varargs nobody passed. All text
# goes through TextUnformatted. Selectable labels are never feed text either
# (a title with "##" in it would cut the label): they are counts and dates.

text(s::AbstractString) = (s = String(s); GC.@preserve s G.ImGui_TextUnformatted(pointer(s), pointer(s) + sizeof(s)); nothing)
function wrapped(s::AbstractString)
    G.ImGui_PushTextWrapPos(0f0)
    text(s)
    G.ImGui_PopTextWrapPos()
end
function colored(f, col::Ref{G.ImVec4})
    G.ImGui_PushStyleColor(Int(G.ImGuiCol_Text), col)
    try
        f()
    finally
        G.ImGui_PopStyleColor(1)
    end
end
dim(s::AbstractString; wrap::Bool = false) = colored(() -> wrap ? wrapped(s) : text(s), C_DIM)
sameline() = G.ImGui_SameLine(0f0, -1f0)
button(label::AbstractString) = G.ImGui_Button(label, ZERO)
function tooltip(s::AbstractString)
    if G.ImGui_BeginItemTooltip()
        G.ImGui_PushTextWrapPos(G.ImGui_GetFontSize() * 30f0)
        text(s)
        G.ImGui_PopTextWrapPos()
        G.ImGui_EndTooltip()
    end
end

_fontfile(p) = isfile(p) && lowercase(splitext(p)[2]) in (".ttf", ".otf", ".ttc") ? p : nothing
_fc(pattern) = Sys.which("fc-match") === nothing ? nothing :
    _fontfile(try String(readchomp(`fc-match -f '%{file}' $pattern`)) catch; "" end)

"""A sans-serif font from fontconfig, or nothing (imgui then uses its built-in font)."""
find_font() = _fc("sans")

"""
Fonts to merge behind `main` so feed text in other scripts draws: whatever
fontconfig picks for a check mark, an arrow and a CJK ideograph, when that is
not `main` itself. (Colour emoji would need an outline emoji font; Noto Color
Emoji is bitmaps only, which imgui's loader cannot scale.)
"""
fallback_fonts(main) =
    unique!(filter(p -> p !== nothing && p != main,
                   [_fc("sans:charset=$(string(c; base = 16))") for c in (0x2713, 0x2192, 0x65e5)]))

# ── dates for display ───────────────────────────────────────────────────────

function short_date(t::Integer, raw::AbstractString)
    t == 0 && return isempty(raw) ? "—" : first(raw, 10)
    d = unix2datetime(t)
    return year(d) == year(now(UTC)) ? Dates.format(d, "u d") : Dates.format(d, "yyyy-mm-dd")
end
long_date(t::Integer, raw::AbstractString) =
    t == 0 ? raw : Libc.strftime("%a %-d %b %Y, %H:%M", t)          # local time

# ── the app ─────────────────────────────────────────────────────────────────

mutable struct App
    win::Ptr{W.GLFWwindow}
    ctx::Ptr{G.ImGuiContext}
    io::Ptr{UInt8}
    off_display::Int
    off_text_input::Int
    db::Db
    own_db::Bool
    fetcher::Fetcher
    feeds::Vector{FeedInfo}
    names::Dict{Int,String}
    sel_feed::Int                  # 0: every feed's items
    items::Vector{StoredItem}
    sel_item::Int                  # 0: none
    scroll_to::Bool
    unread_only::Base.RefValue{Bool}
    urlbuf::Vector{UInt8}
    status::String
    armed::Int                     # the feed "Remove" was clicked for once; 0 when none
    reload_feeds::Bool
    reload_items::Bool
    hot::Int                       # frames to draw before sleeping again
    frames::Int
    auto_every::Float64            # seconds between automatic refreshes; 0 never
    last_auto::Float64
    font_size::Float32
    fbw::Base.RefValue{Cint}
    fbh::Base.RefValue{Cint}
    vtx::Int
end

function _glfw_error()
    d = Ref{Ptr{UInt8}}(C_NULL)
    c = W.glfwGetError(d)
    return d[] == C_NULL ? "GLFW error $c" : unsafe_string(d[])
end

function App(db::Db, own_db::Bool; width::Integer = 1280, height::Integer = 800,
             visible::Bool = true, vsync::Bool = visible,
             font::Union{Nothing,AbstractString} = find_font(), font_size::Real = 17,
             auto_every::Real = 30 * 60)
    haskey(ENV, "DISPLAY") ||
        error("FeedReader.run needs an X display (this GLFW is X11; Xwayland's is :1 here)")
    # Pick X11 outright rather than let GLFW probe for a Wayland it was not built with.
    W.glfwPlatformSupported(W.GLFW_PLATFORM_X11()) != 0 &&
        W.glfwInitHint(W.GLFW_PLATFORM(), W.GLFW_PLATFORM_X11())
    W.glfwInit() == W.GLFW_TRUE() || error("glfwInit failed: $(_glfw_error())")
    W.glfwWindowHint(W.GLFW_CONTEXT_VERSION_MAJOR(), 3)
    W.glfwWindowHint(W.GLFW_CONTEXT_VERSION_MINOR(), 3)
    W.glfwWindowHint(W.GLFW_OPENGL_PROFILE(), W.GLFW_OPENGL_CORE_PROFILE())
    W.glfwWindowHint(W.GLFW_VISIBLE(), visible ? W.GLFW_TRUE() : W.GLFW_FALSE())
    # Opaque returns lose their pointee in DWARF: cast once, here.
    win = Ptr{W.GLFWwindow}(W.glfwCreateWindow(width, height, "FeedReader", C_NULL, C_NULL))
    if win == C_NULL
        err = _glfw_error()
        W.glfwTerminate()
        error("glfwCreateWindow failed: $err")
    end
    W.glfwMakeContextCurrent(win)
    vsync && W.glfwSwapInterval(Cint(1))

    ctx = G.ImGui_CreateContext(C_NULL)
    ctx == C_NULL && error("ImGui_CreateContext returned NULL")
    io = Ptr{UInt8}(G.ImGui_GetIO())
    off(f) = G.member_offset("ImGuiIO", f)
    # No imgui.ini: the layout is fixed by the code, and the default path is the cwd.
    unsafe_store!(Ptr{Ptr{UInt8}}(io + off("IniFilename")), C_NULL)
    G.ImGui_StyleColorsDark(C_NULL)
    sp = Ptr{UInt8}(G.ImGui_GetStyle())
    soff(f) = G.member_offset("ImGuiStyle", f)
    for (f, v) in (("WindowRounding", 0f0), ("ChildRounding", 4f0), ("FrameRounding", 4f0),
                   ("WindowBorderSize", 0f0))
        unsafe_store!(Ptr{Cfloat}(sp + soff(f)), v)
    end
    # Opaque window background: the dark style's is 94% alpha.
    bg = sp + soff("Colors") + sizeof(G.ImVec4) * Int(G.ImGuiCol_WindowBg)
    unsafe_store!(Ptr{G.ImVec4}(bg), vec4(_BG..., 1))
    if font !== nothing
        atlas = unsafe_load(Ptr{Ptr{Cvoid}}(io + off("Fonts")))
        f = G.ImFontAtlas_AddFontFromFileTTF(atlas, String(font), Cfloat(font_size), C_NULL, C_NULL)
        if f == C_NULL
            @warn "FeedReader: could not load font $font; using imgui's built-in one"
        else
            unsafe_store!(Ptr{Cfloat}(sp + soff("FontSizeBase")), Cfloat(font_size))
            # imgui 1.92 rasterises glyphs on demand: a merged font is only read
            # for the characters the ones before it lack.
            for fb in fallback_fonts(font)
                cfg = zeros(UInt8, 512)
                GC.@preserve cfg begin
                    G.ImFontConfig_ImFontConfig(pointer(cfg))
                    unsafe_store!(pointer(cfg) + G.member_offset("ImFontConfig", "MergeMode"), 0x01)
                    G.ImFontAtlas_AddFontFromFileTTF(atlas, fb, Cfloat(font_size), pointer(cfg), C_NULL)
                end
            end
        end
    end
    G.ImGui_ImplGlfw_InitForOpenGL(win, true) || error("ImGui_ImplGlfw_InitForOpenGL failed")
    G.ImGui_ImplOpenGL3_Init(C_NULL)          || error("ImGui_ImplOpenGL3_Init failed")

    return App(win, ctx, io, off("DisplaySize"), off("WantTextInput"), db, own_db, Fetcher(),
               FeedInfo[], Dict{Int,String}(), 0, StoredItem[], 0, false, Ref(false),
               zeros(UInt8, 2048), "", 0, true, true, 2, 0, Float64(auto_every), time(),
               Float32(font_size), Ref{Cint}(0), Ref{Cint}(0), 0)
end

function close!(app::App)
    close(app.fetcher)
    if app.win != C_NULL
        G.ImGui_ImplOpenGL3_Shutdown()
        G.ImGui_ImplGlfw_Shutdown()
        G.ImGui_DestroyContext(app.ctx)
        W.glfwDestroyWindow(app.win)
        W.glfwTerminate()
        app.win = C_NULL
    end
    app.own_db && close(app.db)
    return
end

# ── state changes ───────────────────────────────────────────────────────────

function reload!(app::App)
    if app.reload_feeds
        app.feeds = feeds(app.db)
        empty!(app.names)
        for f in app.feeds
            app.names[f.id] = display_title(f)
        end
        app.sel_feed != 0 && !haskey(app.names, app.sel_feed) && (app.sel_feed = 0; app.reload_items = true)
        app.reload_feeds = false
    end
    if app.reload_items
        app.items = items(app.db, app.sel_feed == 0 ? nothing : app.sel_feed; unread_only = app.unread_only[])
        app.reload_items = false
    end
    return
end

function select_feed!(app::App, id::Int)
    app.sel_feed == id && return
    app.sel_feed = id
    app.sel_item = 0
    app.armed = 0
    app.reload_items = true
end

function select_item!(app::App, id::Int)
    app.sel_item = id
    k = findfirst(it -> it.id == id, app.items)
    k === nothing && return
    it = app.items[k]
    if !it.read
        mark_read!(app.db, id)
        app.items[k] = with_read(it, true)
        app.reload_feeds = true            # the unread counts
    end
end

function toggle_read!(app::App, k::Int)
    it = app.items[k]
    mark_read!(app.db, it.id, !it.read)
    app.items[k] = with_read(it, !it.read)
    app.reload_feeds = true
end

function refresh!(app::App, id::Int)
    busy(app.fetcher, id) && return
    url = get(() -> feed_url(app.db, id), Dict(f.id => f.url for f in app.feeds), id)
    isempty(url) || start!(app.fetcher, id, url)
end
refresh_all!(app::App) = (foreach(f -> refresh!(app, f.id), app.feeds); app.last_auto = time())

function on_result!(app::App, id::Int, url::String, res)
    name = get(app.names, id, url)
    if res isa Feed
        n = store!(app.db, id, res)
        app.status = n.new == 0 ? "$name: nothing new" : "$name: $(n.new) new"
    else
        set_error!(app.db, id, _message(res))
        app.status = "$name: failed"
    end
    app.reload_feeds = true
    (app.sel_feed == 0 || app.sel_feed == id) && (app.reload_items = true)
end

function add_feed!(app::App)
    b = app.urlbuf
    url = strip(GC.@preserve b unsafe_string(pointer(b)))
    isempty(url) && return
    if !occursin(r"^(https?|file)://"i, url)
        app.status = "Not a feed URL: $url"
        return
    end
    id = subscribe!(app.db, url)
    fill!(b, 0x00)
    app.reload_feeds = true
    select_feed!(app, id)
    refresh!(app, id)
    app.status = "Added $url"
end

function remove_feed!(app::App, id::Int)
    unsubscribe!(app.db, id)
    app.status = "Removed $(get(app.names, id, "feed"))"
    app.armed = 0
    app.sel_feed = 0
    app.sel_item = 0
    app.reload_feeds = app.reload_items = true
end

"""Open an http(s) link in the desktop's browser (nothing else gets opened)."""
function open_url(url::AbstractString)
    occursin(r"^https?://"i, url) || return false
    exe = Sys.which("xdg-open")
    exe === nothing && return false
    run(pipeline(`$exe $url`; stdout = devnull, stderr = devnull); wait = false)
    return true
end

# ── panes ───────────────────────────────────────────────────────────────────

const _WINDOW_FLAGS = Int(G.ImGuiWindowFlags_NoTitleBar) | Int(G.ImGuiWindowFlags_NoResize) |
                      Int(G.ImGuiWindowFlags_NoMove) | Int(G.ImGuiWindowFlags_NoCollapse) |
                      Int(G.ImGuiWindowFlags_NoSavedSettings) | Int(G.ImGuiWindowFlags_NoBringToFrontOnFocus)
const _ROW = Int(G.ImGuiSelectableFlags_SpanAllColumns)

function ui!(app::App)
    io = app.io
    dw = unsafe_load(Ptr{Cfloat}(io + app.off_display))
    dh = unsafe_load(Ptr{Cfloat}(io + app.off_display + 4))
    G.ImGui_SetNextWindowPos(Ref(vec2(0, 0)), Int(G.ImGuiCond_Always), ZERO)
    G.ImGui_SetNextWindowSize(Ref(vec2(dw, dh)), Int(G.ImGuiCond_Always))
    G.ImGui_Begin("FeedReader", C_NULL, _WINDOW_FLAGS)
    avail = G.ImGui_GetContentRegionAvail()
    lw = clamp(0.22f0 * avail.x, 230f0, 340f0)
    mw = clamp(0.36f0 * avail.x, 320f0, 600f0)
    G.ImGui_BeginChild("##feeds", Ref(vec2(lw, 0)), Int(G.ImGuiChildFlags_Borders), 0)
    feeds_pane!(app)
    G.ImGui_EndChild()
    sameline()
    G.ImGui_BeginChild("##items", Ref(vec2(mw, 0)), Int(G.ImGuiChildFlags_Borders), 0)
    items_pane!(app)
    G.ImGui_EndChild()
    sameline()
    G.ImGui_BeginChild("##item", Ref(vec2(0, 0)), Int(G.ImGuiChildFlags_Borders), 0)
    item_pane!(app)
    G.ImGui_EndChild()
    G.ImGui_End()
    keys!(app)
    return
end

function feed_row!(app::App, id::Int, title::String, unread::Int, err::String, url::String)
    G.ImGui_TableNextRow(0, 0f0)
    G.ImGui_TableNextColumn()
    isbusy = id != 0 && busy(app.fetcher, id)
    col = isbusy ? C_BUSY : !isempty(err) ? C_ERR : unread > 0 ? C_UNREAD : C_READ
    label = (isbusy ? "…" : !isempty(err) ? "!" : unread > 0 ? string(unread) : "") * "##feed$id"
    clicked = false
    colored(col) do
        clicked = G.ImGui_Selectable(label, app.sel_feed == id, _ROW, ZERO)
        id == 0 || tooltip(isempty(err) ? url : "$url\n\n$err")
        G.ImGui_TableNextColumn()
        text(title)
    end
    clicked && select_feed!(app, id)
end

function feeds_pane!(app::App)
    G.ImGui_SeparatorText("Feeds")
    footer = 3 * G.ImGui_GetFrameHeightWithSpacing() + 2 * G.ImGui_GetTextLineHeightWithSpacing()
    G.ImGui_BeginChild("##feedlist", Ref(vec2(0, -footer)), 0, 0)
    if G.ImGui_BeginTable("##ft", 2, 0, ZERO, 0f0)
        G.ImGui_TableSetupColumn("n", Int(G.ImGuiTableColumnFlags_WidthFixed), 2.6f0 * app.font_size, 0)
        G.ImGui_TableSetupColumn("t", Int(G.ImGuiTableColumnFlags_WidthStretch), 0f0, 0)
        total = sum(f -> f.unread, app.feeds; init = 0)
        feed_row!(app, 0, "All items", total, "", "")
        for f in app.feeds
            feed_row!(app, f.id, display_title(f), f.unread, f.error, f.url)
        end
        G.ImGui_EndTable()
    end
    isempty(app.feeds) && dim("No feeds yet. Paste a feed URL below.", wrap = true)
    G.ImGui_EndChild()

    G.ImGui_SetNextItemWidth(-1f0)
    b = app.urlbuf
    entered = GC.@preserve b G.ImGui_InputTextWithHint("##url", "https://… feed URL", pointer(b), length(b),
                                                       Int(G.ImGuiInputTextFlags_EnterReturnsTrue), C_NULL, C_NULL)
    (button("Add") || entered) && (add_feed!(app); app.hot = 4)
    sameline()
    button("Refresh all") && refresh_all!(app)
    if app.sel_feed != 0
        sameline()
        if app.armed == app.sel_feed
            colored(C_ERR) do
                button("Really remove?") && remove_feed!(app, app.sel_feed)
            end
        else
            button("Remove") && (app.armed = app.sel_feed)
        end
    end
    n = length(app.fetcher.jobs)
    dim(string(length(app.feeds), " feeds · ", sum(f -> f.unread, app.feeds; init = 0), " unread",
               n > 0 ? " · fetching $n…" : ""))
    isempty(app.status) || dim(app.status)
end

function items_pane!(app::App)
    title = app.sel_feed == 0 ? "All items" : get(app.names, app.sel_feed, "")
    G.ImGui_SeparatorText(title)
    if app.sel_feed == 0
        button("Refresh all##i") && refresh_all!(app)
    else
        button("Refresh") && refresh!(app, app.sel_feed)
    end
    sameline()
    if button("Mark all read")
        mark_all_read!(app.db, app.sel_feed == 0 ? nothing : app.sel_feed)
        app.reload_feeds = app.reload_items = true
    end
    sameline()
    G.ImGui_Checkbox("Unread only", app.unread_only) && (app.reload_items = true)
    f = app.sel_feed == 0 ? nothing : findfirst(x -> x.id == app.sel_feed, app.feeds)
    if f !== nothing && !isempty(app.feeds[f].error)
        colored(() -> wrapped(app.feeds[f].error), C_ERR)
    end
    G.ImGui_Separator()
    G.ImGui_BeginChild("##itemlist", ZERO, 0, 0)
    if isempty(app.items)
        dim(app.unread_only[] ? "Nothing unread." : "No items.")
    elseif G.ImGui_BeginTable("##it", 2, 0, ZERO, 0f0)
        G.ImGui_TableSetupColumn("d", Int(G.ImGuiTableColumnFlags_WidthFixed), 5.6f0 * app.font_size, 0)
        G.ImGui_TableSetupColumn("t", Int(G.ImGuiTableColumnFlags_WidthStretch), 0f0, 0)
        pick = 0
        for it in app.items
            G.ImGui_TableNextRow(0, 0f0)
            G.ImGui_TableNextColumn()
            colored(it.read ? C_READ : C_UNREAD) do
                G.ImGui_Selectable(short_date(it.published, it.date) * "##item$(it.id)",
                                   it.id == app.sel_item, _ROW, ZERO) && (pick = it.id)
                if it.id == app.sel_item && app.scroll_to
                    G.ImGui_SetScrollHereY(0.5f0)
                    app.scroll_to = false
                end
                app.sel_feed == 0 && tooltip(get(app.names, it.feed_id, ""))
                G.ImGui_TableNextColumn()
                text(isempty(it.title) ? "(untitled)" : it.title)
            end
        end
        G.ImGui_EndTable()
        pick != 0 && select_item!(app, pick)
    end
    G.ImGui_EndChild()
end

function item_pane!(app::App)
    k = findfirst(it -> it.id == app.sel_item, app.items)
    if k === nothing
        dim(isempty(app.items) ? "" : "Pick an item. j / k move through the list.", wrap = true)
        return
    end
    it = app.items[k]
    G.ImGui_PushFont(C_NULL, 1.35f0 * app.font_size)
    wrapped(isempty(it.title) ? "(untitled)" : it.title)
    G.ImGui_PopFont()
    meta = filter(!isempty, [long_date(it.published, it.date), it.author, get(app.names, it.feed_id, "")])
    dim(join(meta, "  ·  "), wrap = true)
    if !isempty(it.link)
        G.ImGui_TextLink(it.link) && open_url(it.link)
        tooltip("Open in the browser")
        sameline()
        G.ImGui_SmallButton("Copy link") && G.ImGui_SetClipboardText(it.link)
    end
    button(it.read ? "Mark unread" : "Mark read") && toggle_read!(app, k)
    G.ImGui_Separator()
    G.ImGui_BeginChild("##summary", ZERO, 0, 0)
    isempty(it.summary) ? dim("(no summary)") : wrapped(it.summary)
    G.ImGui_EndChild()
end

function keys!(app::App)
    unsafe_load(Ptr{Bool}(app.io + app.off_text_input)) && return
    step = G.ImGui_IsKeyPressed(G.ImGuiKey_J, true) ? 1 : G.ImGui_IsKeyPressed(G.ImGuiKey_K, true) ? -1 : 0
    if step != 0 && !isempty(app.items)
        k = findfirst(it -> it.id == app.sel_item, app.items)
        k = k === nothing ? (step > 0 ? 1 : length(app.items)) : clamp(k + step, 1, length(app.items))
        select_item!(app, app.items[k].id)
        app.scroll_to = true
    end
    G.ImGui_IsKeyPressed(G.ImGuiKey_R, false) && refresh_all!(app)
    return
end

# ── the loop ────────────────────────────────────────────────────────────────

function frame!(app::App; capture::Bool = false)
    for (id, url, res) in poll!(app.fetcher)           # curl → expat → Julia, here
        on_result!(app, id, url, res)
    end
    (app.reload_feeds || app.reload_items) && (reload!(app); app.hot = max(app.hot, 2))
    G.ImGui_ImplOpenGL3_NewFrame()
    G.ImGui_ImplGlfw_NewFrame()
    G.ImGui_NewFrame()
    ui!(app)
    G.ImGui_Render()
    W.glfwGetFramebufferSize(app.win, app.fbw, app.fbh)
    w, h = app.fbw[], app.fbh[]
    gl_viewport(w, h)
    gl_clear_color(_BG...)
    gl_clear()
    dd = G.ImGui_GetDrawData()
    G.ImGui_ImplOpenGL3_RenderDrawData(dd)
    app.vtx = Int(unsafe_load(dd).TotalVtxCount)
    pixels = capture ? (gl_read(w, h), Int(w), Int(h)) : nothing
    W.glfwSwapBuffers(app.win)
    app.frames += 1
    return pixels
end

# Sleep until there is something to draw: input, a transfer in flight, a
# change still settling (imgui needs a frame or two after a click).
function wait_events!(app::App, fixed::Bool)
    if fixed || app.hot > 0 || !isempty(app.fetcher)
        W.glfwPollEvents()
        app.hot = max(app.hot - 1, 0)
    else
        t0 = time()
        W.glfwWaitEventsTimeout(0.5)
        time() - t0 < 0.45 && (app.hot = 3)         # woken by an event, not the timeout
    end
end

function _write_ppm(path::AbstractString, rgba::Vector{UInt8}, w::Int, h::Int)
    open(path, "w") do io
        write(io, "P6\n$w $h\n255\n")
        for y in h-1:-1:0                           # GL rows run bottom to top
            for x in 0:w-1
                i = 4 * (y * w + x)
                write(io, rgba[i+1], rgba[i+2], rgba[i+3])
            end
        end
    end
end

"""
    FeedReader.run(; db = default_db_path(), width = 1280, height = 800,
                   refresh = true, frames = 0, visible = true, screenshot = "",
                   feed = 0, item = 0) -> NamedTuple

Open the reader on `db` (a path or an open `Db`). `refresh` fetches every feed
at start, and again every 30 minutes while it is open. `frames > 0` draws that
many frames and closes; `visible = false` keeps the window hidden (needs
`frames`); `screenshot` saves the last frame as a PPM. `feed`/`item` preselect.

Keys: j / k next and previous item, r refresh all.
"""
function run(; db::Union{Db,AbstractString} = default_db_path(), width::Integer = 1280,
             height::Integer = 800, refresh::Bool = true, frames::Integer = 0,
             visible::Bool = true, screenshot::AbstractString = "", feed::Integer = 0,
             item::Integer = 0, font_size::Real = 17)
    visible || frames > 0 || throw(ArgumentError("a hidden window needs frames > 0"))
    own = !(db isa Db)
    d = own ? open_db(db) : db
    app = try
        App(d, own; width, height, visible, vsync = visible && frames == 0, font_size)
    catch
        own && close(d)
        rethrow()
    end
    nonbg = -1
    try
        reload!(app)
        feed != 0 && select_feed!(app, Int(feed))
        reload!(app)
        item != 0 && select_item!(app, Int(item))
        refresh && refresh_all!(app)
        while W.glfwWindowShouldClose(app.win) == 0
            frames > 0 && app.frames >= frames && break
            wait_events!(app, frames > 0)
            app.auto_every > 0 && frames == 0 && time() - app.last_auto > app.auto_every && refresh_all!(app)
            last = frames > 0 && app.frames == frames - 1
            px = frame!(app; capture = last)
            if px !== nothing
                buf, w, h = px
                bg = round.(UInt8, 255 .* _BG)
                nonbg = count(i -> buf[i] != bg[1] || buf[i+1] != bg[2] || buf[i+2] != bg[3], 1:4:length(buf))
                isempty(screenshot) || _write_ppm(screenshot, buf, w, h)
            end
        end
        return (frames = app.frames, vertices = app.vtx, nonbg_pixels = nonbg,
                feeds = length(app.feeds), items = length(app.items), selected = app.sel_item)
    catch e
        e isa InterruptException || rethrow()
        return (frames = app.frames, vertices = app.vtx, nonbg_pixels = nonbg,
                feeds = length(app.feeds), items = length(app.items), selected = app.sel_item)
    finally
        close!(app)
    end
end
