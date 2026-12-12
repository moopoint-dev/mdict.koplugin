--[[--
Chooses and owns the WebView renderer, and builds popup widgets with it.

On Android the renderer is the system WebView, through the dex bridge. On Kindles with
firmware 5.16 to 5.18 it can be the Kindle's own browser (see renderers/kindle_browser.lua).
On desktops it is Chromium for development: over its DevTools
pipe when MDICT_CHROMIUM names its binary, or through Playwright when MDICT_CHROMIUM_BRIDGE
names tools/chromium-bridge/bridge.js. Anywhere else, or when the renderer fails, MDict
entries fall back to KOReader's MuPDF widget.
]]

local logger = require("logger")
local Search = require("mdict/search")

local Manager = {
    renderer = nil,
    failed = nil, -- reason the renderer is unavailable for this session
    notified = false,
    vertical_seen = {}, -- dictionary id -> whether its last entry was vertical
    timeouts = 0, -- entries in a row the WebView did not lay out in time (see Manager.widget)
    MAX_TIMEOUTS = 2,
}

local function plugin_dir()
    local src = debug.getinfo(1, "S").source
    return (src:match("^@(.*)/renderers/[^/]+$")) or "."
end
Manager.plugin_dir = plugin_dir

local function info_log(...) logger.info("MDict:", ...) end

local function kindle_shim() return plugin_dir() .. "/kindle/kindle_shim.so" end

local function kindle_problems(KB, shim)
    local problems = require("mdict/kindletest").problems({ is_kindle = true, shim = shim })
    local avail = KB.availableMemory()
    if #problems == 0 and avail and avail < KB.MIN_MEMORY then
        problems[1] = string.format("only %d MB of memory is available", math.floor(avail / 1048576))
    end
    return problems
end

-- The Kindle's browser as a bridge, unless the reader turned it off or something stands in the way.
-- Returns the bridge, or nil, why, and whether to say nothing: on by default, it quietly leaves
-- Kindles that cannot run it (another firmware, no display server, little memory...) to MuPDF.
local function kindle_bridge(state)
    local setting = state.settings and state.settings.kindle_browser
    if setting == false then return nil, "off" end
    local KB = require("renderers/kindle_browser")
    local shim = kindle_shim()
    KB.killOrphans()
    local problems = kindle_problems(KB, shim)
    if #problems > 0 then return nil, table.concat(problems, " "), setting == nil end
    -- the first lookup waits for the browser (14 s on a Paperwhite 4) and its first page
    local UIManager = require("ui/uimanager")
    local _ = require("gettext")
    Manager.starting = require("ui/widget/infomessage"):new{
        text = _("Starting the Kindle's browser to lay out entries. The first lookup takes about 20 seconds; "
            .. "the next ones are quicker."),
    }
    UIManager:show(Manager.starting)
    if UIManager.forceRePaint then UIManager:forceRePaint() end
    local scr = require("device").screen
    -- Pages come from the browser's screencast, whose frames are in device pixels only at a
    -- whole pixel ratio: 2 on a 300 ppi Kindle, with entries zoomed to the size Android's 1.875
    -- gives them.
    local ratio = scr and scr.getDPI and scr:getDPI() / 160 or 2
    local dpr = math.max(1, math.floor(ratio + 0.5))
    local bridge, err = KB.bridge({
        shim = shim,
        screen = scr and { w = scr:getWidth(), h = scr:getHeight() },
        dpr = dpr,
        log = info_log,
        storage_dir = require("datastorage"):getSettingsDir() .. "/mdict-storage",
    })
    if bridge then bridge.zoom = ratio / dpr end
    return bridge, err
end

local function make_bridge(state)
    local AndroidBridge = require("renderers/android_bridge")
    if AndroidBridge.isAvailable() then
        return AndroidBridge.new(plugin_dir() .. "/android/mdict-bridge.dex")
    end
    local Device = require("device")
    if Device.isKindle and Device:isKindle() then return kindle_bridge(state) end
    local chromium = os.getenv("MDICT_CHROMIUM")
    if chromium and chromium ~= "" then
        local Cdp = require("renderers/cdp_pipe")
        local profile = (os.getenv("TMPDIR") or "/tmp") .. "/mdict-chromium-profile"
        local cdp, err = Cdp.spawn({ exe = chromium,
            args = { "--headless=new", "--no-sandbox", "--remote-debugging-pipe", "--hide-scrollbars",
                     "--user-data-dir=" .. profile, "about:blank" },
            env = { "HOME=" .. profile, "PATH=" .. (os.getenv("PATH") or "/usr/bin:/bin") } })
        if not cdp then return nil, err end
        return require("renderers/cdp_bridge").new({ cdp = cdp, max_slots = 3, log = info_log,
            dpr = tonumber(os.getenv("MDICT_CHROMIUM_DPR")) or 1, decode = require("renderers/png").decodeInto,
            screencast = os.getenv("MDICT_CHROMIUM_SCREENSHOTS") ~= "1" and { format = "png" } or nil })
    end
    local script = os.getenv("MDICT_CHROMIUM_BRIDGE")
    if script and script ~= "" then
        local ChromiumBridge = require("renderers/chromium_bridge")
        return ChromiumBridge.new({ script = script, node_path = os.getenv("NODE_PATH"),
                                    dpr = tonumber(os.getenv("MDICT_CHROMIUM_DPR")) or 1 })
    end
    return nil, "no WebView on this platform"
end

Manager.IDLE_CHECK = 60 -- seconds between checks whether an idle browser can be closed

-- A browser that is only started for the plugin (the Kindle's) is closed once unused for a while.
function Manager._idleCheck()
    Manager.idle_scheduled = false
    local r = Manager.renderer
    if not (r and r.bridge.idle_close) then return end
    local idle = require("mdict/clock")() - (r.bridge.last_use or 0)
    if idle >= r.bridge.idle_close and next(r.jobs) == nil then
        info_log("closing the idle browser after", math.floor(idle), "s")
        Manager.shutdown()
        return
    end
    Manager.idle_scheduled = true
    require("ui/uimanager"):scheduleIn(Manager.IDLE_CHECK, Manager._idleCheck)
end

--- The renderer, created on first use; nil when entries should use MuPDF.
-- A failed idle preload leaves renderer startup to the next real lookup.
function Manager.get(state, preloading)
    if Manager.renderer then
        local b = Manager.renderer.bridge
        -- (the Kindle's: stopped here when memory runs low)
        local ended = b.checkNow and b:checkNow()
        if ended or (b.alive and not b:alive()) then
            Manager.disable(ended or b.ended or "the browser ended")
            return nil
        end
        b.last_use = require("mdict/clock")()
        return Manager.renderer
    end
    if Manager.failed then return nil end
    if state.settings and state.settings.renderer == "mupdf" then return nil end
    local ok, bridge, err, quiet = pcall(make_bridge, state)
    if not ok then bridge, err = nil, bridge end
    if Manager.starting then
        -- closed once the lookup that started the browser is shown
        local msg, UIManager = Manager.starting, require("ui/uimanager")
        Manager.starting = nil
        UIManager:nextTick(function() UIManager:close(msg) end)
    end
    if not bridge then
        if preloading then return nil end
        Manager.failed = tostring(err)
        logger.info("MDict: WebView renderer unavailable:", Manager.failed)
        local Device = require("device")
        if err ~= "off" and not quiet and Device.isKindle and Device:isKindle() then Manager.notify(Manager.failed) end
        return nil
    end
    local WebRenderer = require("renderers/webview")
    local UIManager = require("ui/uimanager")
    Manager.renderer = WebRenderer.new({
        bridge = bridge,
        logger = logger,
        max_slots = bridge.max_slots,
        resolve = function(dict_id, path)
            local d = state.library and state.library:byId(dict_id)
            if not d then return end
            local file = d:resource(path)
            if bridge.compat_scripts then return require("renderers/kindle_search").file(path, file, d.res_dir) end
            return file
        end,
        schedule = function(seconds, fn) UIManager:scheduleIn(seconds, fn) end,
        unschedule = function(fn) UIManager:unschedule(fn) end,
        -- KOReader's lookup message, shown while the first result is laid out once it is due
        wake_at = state.lookupMessageDue,
        on_wake = state.showLookupMessage,
    })
    if bridge.kindle then
        bridge.idle_close = require("renderers/kindle_browser").IDLE_CLOSE
        bridge.last_use = require("mdict/clock")()
        if not Manager.idle_scheduled then
            Manager.idle_scheduled = true
            UIManager:scheduleIn(Manager.IDLE_CHECK, Manager._idleCheck)
        end
    end
    return Manager.renderer
end

--- Tells the reader once per session that entries use the built-in renderer, and why.
function Manager.notify(reason)
    if Manager.notified then return end
    Manager.notified = true
    local Notification = require("ui/widget/notification")
    local UIManager = require("ui/uimanager")
    local _ = require("gettext")
    local text = _("MDict: WebView rendering failed; using the built-in renderer.")
    local Device = require("device")
    if Device.isKindle and Device:isKindle() then
        reason = tostring(reason)
        -- what kills it without a word is the kernel, when memory runs out
        if reason:find("killed by signal 9", 1, true) then reason = _("the Kindle ran out of memory") end
        text = require("ffi/util").template(
            _("MDict: the Kindle's browser cannot lay out entries (%1); using the built-in renderer."), reason)
    end
    UIManager:show(Notification:new{ text = text })
end

--- Gives up on the renderer for this session (after it failed on a real entry).
function Manager.disable(reason)
    Manager.failed = reason or "failed"
    local Device = require("device")
    if Manager.failed:find("killed by signal 9", 1, true) and Device.isKindle and Device:isKindle() then
        local b = Manager.renderer and Manager.renderer.bridge
        info_log("the browser was killed; memory", b and b.memoryNote and b.memoryNote() or "?",
            "; the kernel's last memory messages:", require("renderers/kindle_browser").oomLines() or "none")
    end
    Manager.shutdown()
    Manager.notify(Manager.failed)
end

function Manager.shutdown()
    Manager.stopSound()
    local r = Manager.renderer
    Manager.renderer = nil
    if r then
        r:close()
        if r.bridge.free then pcall(r.bridge.free, r.bridge) end
    end
    local a = Manager.audio_bridge
    Manager.audio_bridge = nil
    if a then pcall(a.free, a) end
end

-- A bridge that can play audio: the renderer's, or one of its own when the WebView is off.
local function audio_bridge()
    local r = Manager.renderer
    if r and r.bridge.playAudio then return r.bridge end
    if Manager.audio_bridge then return Manager.audio_bridge end
    local AndroidBridge = require("renderers/android_bridge")
    local player, err
    if AndroidBridge.isAvailable() then
        player, err = AndroidBridge.new(plugin_dir() .. "/android/mdict-bridge.dex")
    else
        local Device = require("device")
        if not (Device.isKindle and Device:isKindle()) then return nil end
        player, err = require("renderers/kindle_audio").new(plugin_dir() .. "/kindle/ffmpeg")
    end
    Manager.audio_bridge = player
    return player, err
end

-- Sounds a dictionary has on the web (see playSound) are downloaded once, into the cache.
Manager.SOUND_BLOCK_TIMEOUT, Manager.SOUND_TOTAL_TIMEOUT = 10, 30

local function download(url, path)
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local fs = require("mdict/fs")
    fs.mkdirp(fs.dirname(path))
    local part = path .. ".part"
    local f, ferr = io.open(part, "wb")
    if not f then return nil, ferr end
    socketutil:set_timeout(Manager.SOUND_BLOCK_TIMEOUT, Manager.SOUND_TOTAL_TIMEOUT)
    local ok, code = pcall(function()
        return socket.skip(1, http.request{ url = url, method = "GET", sink = socketutil.file_sink(f) })
    end)
    socketutil:reset_timeout()
    pcall(f.close, f)
    local size = fs.stat(part)
    if ok and code == 200 and size and size > 0 and os.rename(part, path) then return true end
    os.remove(part)
    if not ok then return nil, tostring(code) end
    return nil, type(code) == "number" and ("HTTP " .. code) or tostring(code or "network error")
end

--- Plays a sound from a dictionary: path is the part after sound://, as in the entry;
-- sources, when given, are all the sources the entry gives the sound, in order (paths in the
-- dictionary, http(s) URLs). The first one in the dictionary plays; else the first on the web,
-- downloaded when KOReader is online. Returns true, or nil and a message.
function Manager.playSound(state, dict_title, path, sources)
    local _ = require("gettext")
    local T = require("ffi/util").template
    local Html = require("mdict/html")
    local d = state.library and state.library:byTitle(dict_title)
    if not d then return nil end
    local bridge, player_error = audio_bridge()
    if not bridge then return nil, player_error or _("Dictionary audio is unavailable on this device.") end
    Manager.stopSound()
    local function play(file)
        logger.dbg("MDict: playing", file)
        local ok, err = bridge:playAudio(file)
        if ok then Manager.sound_bridge = bridge end
        return ok, err
    end
    local missing, speex, web
    for _, src in ipairs(sources or { path }) do
        if src:find("^[Hh][Tt][Tt][Pp][Ss]?://") then
            web = web or src
        else
            local p = Html.resourcePath(src, "")
            if (p:match("%.(%w+)$") or ""):lower() == "spx" then
                speex = true
            else
                local file = d:resource(p)
                if file then
                    return play(file)
                end
                missing = missing or p
            end
        end
    end
    if web then
        local name = web:gsub("^%a+://", ""):gsub("[?#].*$", ""):gsub("[^%w%.%-]", "_"):sub(-120)
        local file = d.cache_dir .. "/sounds/" .. d.id .. "/" .. name
        local fs = require("mdict/fs")
        if fs.isFile(file) then return play(file) end
        local token = {}
        Manager.pending_sound = token
        require("ui/network/manager"):runWhenOnline(function()
            if Manager.pending_sound ~= token then return end
            local ok, err = download(web, file)
            if Manager.pending_sound ~= token then return end
            Manager.pending_sound = nil
            local played
            if ok then
                played, err = play(file)
            else
                logger.warn("MDict: cannot download", web, err)
                err = T(_("Could not download the sound: %1"), err)
            end
            if not played and err then
                local Notification = require("ui/widget/notification")
                require("ui/uimanager"):show(Notification:new{ text = err })
            end
        end)
        return Manager.pending_sound == token or Manager.sound_bridge == bridge
    end
    if speex then return nil, _("Dictionary audio in Speex format is unsupported.") end
    return nil, T(_("Sound not found in the dictionary: %1"), missing or path)
end

--- Stops the sound playSound started, if there may be one (the popup went to another result,
-- or closed).
function Manager.stopSound()
    local bridge = Manager.sound_bridge
    Manager.sound_bridge, Manager.pending_sound = nil, nil
    if bridge and bridge.stopAudio then pcall(bridge.stopAudio, bridge) end
end

function Manager.audioState()
    local r = Manager.renderer
    local bridge = Manager.sound_bridge or (r and r.bridge.audioState and r.bridge) or Manager.audio_bridge
    if bridge and bridge.audioState then return bridge:audioState() end
end

--- Text KOReader appended to a result's definition (the "(query : word)" footer).
-- Left out when the query was an internal key (a followed cross reference).
-- shown: the definition KOReader shows (default: the popup's current one).
local function appended(dql, r, shown)
    if type(dql.word) == "string" and require("mdict/lookup").isInternalKey(dql.word) then return "" end
    local def, base = shown or dql.definition, r.definition
    if type(def) == "string" and type(base) == "string" and #def > #base and def:sub(1, #base) == base then
        return def:sub(#base + 1)
    end
    return ""
end

--- Font families a dictionary's stylesheets use (cached per dictionary and stylesheet list).
function Manager.cssFamilies(d, stylesheets)
    local Document = require("renderers/document")
    local Html = require("mdict/html")
    local fs = require("mdict/fs")
    local key = table.concat(stylesheets, "\0")
    d._css_families = d._css_families or {}
    local cached = d._css_families[key]
    if cached ~= nil then return cached or nil end
    local families
    local function scan(path, depth)
        local file = d:resource(path)
        local css = file and fs.readAll(file)
        if not css then return end
        families = Document.cssFamilies(css, families)
        if depth < 2 then
            local base = path:match("^(.*)/[^/]*$") or ""
            for _, ref in ipairs(Html.cssRefs(css)) do
                local p = Html.resourcePath(ref, base)
                if p:lower():match("%.css$") then scan(p, depth + 1) end
            end
        end
    end
    for _, p in ipairs(stylesheets) do scan(p, 0) end
    d._css_families[key] = families or false
    return families or nil
end

-- What a stylesheet needs rewritten for older WebViews: { round = bool, selectors = bool }
-- (see Document.usesRound and Selectors.uses). Each is read once per dictionary.
local function sheet_needs(d, p)
    d._sheet_needs = d._sheet_needs or {}
    local needs = d._sheet_needs[p]
    if needs == nil then
        local file = d:resource(p)
        local css = file and require("mdict/fs").readAll(file)
        needs = {
            round = css and require("renderers/document").usesRound(css) or false,
            selectors = css and require("mdict/selectors").uses(css) or false,
        }
        d._sheet_needs[p] = needs
    end
    return needs
end

Manager.UNROUND_SUFFIX = ".mdict-unround.css"
Manager.FLAT_SUFFIX = ".mdict-flat.css"
Manager.UNROUND_FLAT_SUFFIX = ".mdict-unround-flat.css"
-- Ends each rewritten copy. Bump it when Html.unround or Selectors.flatten change what they
-- write, so that copies an older version made are made again. (At the end: a comment before an
-- @charset rule would void it.)
Manager.REWRITE_MARK = "\n/* mdict rewrite 2 */\n"

local function ends_with(path, s)
    local f = io.open(path, "rb")
    if not f then return false end
    local same = f:seek("end", -#s) ~= nil and f:read(#s) == s
    f:close()
    return same
end

--- Path of a copy of stylesheet p with round() rewritten (Html.unround) and/or its selectors
-- written out (Selectors.flatten), saved next to the extracted sheet so that its relative url()s
-- and @imports still resolve; nil if it cannot be made. Made again when the extracted sheet is
-- newer, or the copy was made by another version of the rewrite (see REWRITE_MARK).
function Manager.rewrittenSheet(d, p, round, selectors)
    local fs = require("mdict/fs")
    local src = d:resource(p)
    if not src then return nil end
    local suffix = round and (selectors and Manager.UNROUND_FLAT_SUFFIX or Manager.UNROUND_SUFFIX)
        or Manager.FLAT_SUFFIX
    local rel = p:gsub("%.[Cc][Ss][Ss]$", "") .. suffix
    local target = d.res_dir .. "/" .. rel
    local _, src_mtime = fs.stat(src)
    local _, mtime = fs.stat(target)
    if not (mtime and src_mtime and mtime >= src_mtime and ends_with(target, Manager.REWRITE_MARK)) then
        local css = fs.readAll(src)
        if not css then return nil end
        if round then css = require("mdict/html").unround(css) end
        if selectors then css = require("mdict/selectors").flatten(css) end
        if not fs.writeAtomic(target, css .. Manager.REWRITE_MARK) then return nil end
    end
    return rel
end

--- The stylesheets a document links, and those the pager still has to rewrite: round() in
-- ({ [href] = true }), and selectors in. A WebView without round() (before Chromium 125) or
-- without :is() and :where() (before Chromium 88) gets saved, rewritten copies: rewriting a
-- 1.6 MB stylesheet in the page, and parsing it a second time there, took 0.9 s each time a
-- document was loaded on a Clear7 (WebView 109). Until the renderer knows (its first document),
-- the pager rewrites them as before.
function Manager.documentSheets(renderer, d, stylesheets)
    local linked, round_left, flat_left = {}, {}, {}
    for i, p in ipairs(stylesheets) do
        local needs = sheet_needs(d, p)
        local round = needs.round and renderer.has_round == false
        local selectors = needs.selectors and renderer.has_selectors == false
        local copy = (round or selectors) and Manager.rewrittenSheet(d, p, round, selectors)
        local href = copy or p
        linked[i] = href
        if needs.round and not (copy and round) then round_left[href] = true end
        if needs.selectors and not (copy and selectors) then flat_left[href] = true end
    end
    return linked, round_left, flat_left
end

--- A dictionary's own setting, else the global one, else the default.
function Manager.dictSetting(settings, dict_id, key, default)
    local own = settings.dicts and settings.dicts[dict_id]
    if own and own[key] ~= nil then return own[key] end
    if settings[key] ~= nil then return settings[key] end
    return default
end

-- Whether a dictionary's entries were vertical last time (remembered across sessions,
-- so its first entry is laid out once, for the right page shape).
local function vertical_seen(settings, id)
    local v = Manager.vertical_seen[id]
    if v == nil and settings.vertical_seen then v = settings.vertical_seen[id] end
    return v
end

local function remember_vertical(settings, id, vertical)
    Manager.vertical_seen[id] = vertical
    settings.vertical_seen = settings.vertical_seen or {}
    if settings.vertical_seen[id] ~= vertical then settings.vertical_seen[id] = vertical end
end

function Manager.searchAvailable(state)
    local settings = state.settings or {}
    if Manager.failed or settings.renderer == "mupdf" then return false end
    if require("renderers/android_bridge").isAvailable() then return true end
    local Device = require("device")
    if not (Device.isKindle and Device:isKindle()) or settings.kindle_browser == false then return false end
    if Manager.renderer then return Manager.renderer.bridge.kindle ~= nil end
    -- The renderer still starts on the first result. Opening the native input is cheap.
    return #kindle_problems(require("renderers/kindle_browser"), kindle_shim()) == 0
end

function Manager.searchProbe(state, candidates, tick, lookup_other)
    local renderer = Manager.get(state)
    local function probe()
        local ok, matches, err = pcall(function()
            return require("renderers/search_probe").run(renderer, candidates, tick)
        end)
        if not ok or err then logger.warn("MDict: could not finish checking search results:", ok and err or matches) end
        if ok then return matches end
    end
    if lookup_other and renderer and renderer.bridge.cached_probe_files then
        -- KOReader yields to UIManager while the sdcv process runs. The WebView
        -- can check Equals during that wait, using the same probe as before.
        local job = renderer:startJob(probe)
        local ok, err = pcall(lookup_other)
        if not ok then
            renderer:cancelJob(job)
            error(err, 0)
        end
        renderer:finishJob(job)
        if job.ok then return job.result end
        return
    end
    if lookup_other then lookup_other() end
    if renderer then return probe() end
end

local function document_options(d, settings, linked, round, flat)
    local user_font = settings.user_font
    if not (user_font and user_font.file and user_font.scope) then user_font = nil end
    return {
        dict_id = d.id, cache_root = d.res_dir, stylesheets = linked,
        round_sheets = round, flat_sheets = flat,
        fonts = settings.fonts, user_font = user_font, user_css = d:userCss(),
    }
end

--- Prepares the last launcher with cached assets only, outside the slots a lookup uses.
function Manager.preloadPreview(state)
    local Preload = require("renderers/preview_preload")
    local d, hint = Preload.read(state.library)
    if not d or require("mdict/integration").isDisabled(d) then return end
    local renderer = Manager.get(state, true)
    if not (renderer and renderer.bridge.preview_pause and renderer.bridge.browser_major == hint.browser_major)
            or next(renderer.jobs) then return end
    local doc = document_options(d, state.settings, hint.stylesheets, hint.round_sheets, hint.flat_sheets)
    doc.search = "monokakido"
    doc.css_families = doc.user_font and hint.css_families or nil
    renderer:preloadPreview(doc, hint.html, function() return Preload.isCurrent(d, hint) end, function(job)
        if job.ok and job.result then info_log("preloaded preview WebView for", d.title) end
    end)
end

--- A WebScrollWidget for an MDict result in a DictQuickLookup, or nil to use MuPDF.
-- opts (for laying out a result ahead): definition (the result's own, instead of the shown
-- one's), avoid (renderer slot ids to leave alone), background (in a background job).
function Manager.widget(state, dql, r, opts)
    local search = r.mdict.search
    local resize = dql.mdict_resize_entry
    local previous_entry = resize and resize.result == r and resize.entry
    if search and not Manager.searchAvailable(state) then return nil end
    if not opts then
        local ready = Manager.takePrefetched(dql, r)
        if ready then return ready end
        -- with one page (the Kindle's browser), another result being laid out ahead holds it
        local p = dql and dql.mdict_prefetch
        if p and p.job and not p.job.done and Manager.renderer and Manager.renderer.max_slots < 2 then
            local job = p.job
            Manager.dropPrefetch(dql)
            -- (it lets the page go once what it asked the browser for is done)
            Manager.renderer:finishJob(job)
        end
    end
    opts = opts or {}
    local renderer = Manager.get(state)
    if not renderer then return nil end
    local d = state.library:byId(r.mdict.id)
    if not d then return nil end
    local settings = state.settings or {}
    local article_writing = Manager.dictSetting(settings, d.id, "writing", "auto")
    local writing = search and "horizontal" or article_writing
    local vertical_hint = writing == "vertical"
    if writing == "auto" then vertical_hint = vertical_seen(settings, d.id) or false end
    local clock = require("renderers/webview").clock
    local t_html = clock()
    local stylesheets, body = d:stylesheetsOf(r.mdict.html)
    if not search then body = body .. '<div class="mdict-query">' .. appended(dql, r, opts.definition) .. "</div>" end
    local Device = require("device")
    local eink = settings.eink
    if eink == nil then eink = Device:hasEinkScreen() end
    local WebScrollWidget = require("widgets/webscrollwidget")
    local linked, round_sheets, flat_sheets = Manager.documentSheets(renderer, d, stylesheets)
    local t0 = clock()
    t_html = t0 - t_html
    local doc = document_options(d, settings, linked, round_sheets, flat_sheets)
    doc.search = search and search.kind
    doc.search_template = search and search.kind == "hkoup" and d.search_command
        and (tostring(d.search_command) .. "\0" .. body) or nil
    -- The HKOUP controller initializes against this article's own DOM.
    doc.reload = not search and body:find("data-hkoup-script-book", 1, true) ~= nil
    doc.css_families = doc.user_font and Manager.cssFamilies(d, stylesheets) or nil
    local widget, err = WebScrollWidget.create{
        renderer = renderer,
        doc = doc,
        entry = {
            html = body,
            search = search,
            article_link = r.mdict.article_link,
            inline_article = search and function(href)
                local html = Search.inlineArticle(d, href)
                if not html then return end
                local sheets, article = d:stylesheetsOf(html)
                local styles, round, flat = Manager.documentSheets(renderer, d, sheets)
                return { html = article, stylesheets = styles, round_sheets = round, flat_sheets = flat,
                    writing = article_writing }
            end or nil,
            anchor = r.mdict.anchor,
            clicks = previous_entry and previous_entry.clicks,
            topic_scroll = previous_entry and previous_entry.topic_scroll,
            zoom = ((dql.dict_font_size or 20) / 20) * (settings.zoom or 1) * (renderer.bridge.zoom or 1),
            eink = eink,
            writing = writing,
            pagination = Manager.dictSetting(settings, d.id, "pagination", "auto"),
        },
        vertical_hint = vertical_hint,
        on_layout = not search and function(box) remember_vertical(settings, d.id, box.vertical) end or nil,
        avoid_slots = opts.avoid,
        label = d.title,
        background = opts.background,
        width = dql.content_width,
        height = dql.definition_height,
        dialog = dql,
        highlight_text_selection = true,
        invert_vertical_swipes = settings.invert_vertical_swipes,
        flash_turns = settings.flash_page_turns and Device:hasEinkScreen() or false,
        grey_pages = Device:hasEinkScreen() and not (Device.hasColorScreen and Device:hasColorScreen()) or false,
        html_link_tapped_callback = function(link)
            local sound = require("mdict/html").soundPath(link.uri)
            if sound and state.playSound then return state.playSound(dql.dictionary, sound, link.sources) end
            dql.html_dictionary_link_tapped_callback(dql.dictionary, link)
        end,
        on_clear_search = function()
            dql.in_definition_search = false
            if dql.shw_widget then dql.shw_widget:setTapScrollEnabled(true) end
        end,
    }
    logger.info(string.format("MDict: laid out %s (%.0f KB, prepared in %.0f ms) in %.0f ms: %d pages",
        r.mdict.key, #r.mdict.html / 1024, t_html * 1000, (clock() - t0) * 1000,
        widget and widget.htmlbox_widget.page_count or 0))
    if not widget then
        if opts.background then return nil, err end
        logger.warn("MDict: WebView could not show", d.title, r.mdict.key, err)
        local b = renderer.bridge
        local timed_out = err and err:find("timeout", 1, true)
        if (b.alive and not b:alive()) or (err and not timed_out and (err:find("^open") or err:find("^load"))) then
            Manager.disable(err)
        elseif timed_out and not b.android then
            -- An entry that took too long (a heavy page, fonts extracted for the first time) is
            -- shown by MuPDF. Android can replace the timed-out WebView. On the Kindle the
            -- shared browser is given up for the session after consecutive timeouts.
            Manager.timeouts = Manager.timeouts + 1
            if Manager.timeouts >= Manager.MAX_TIMEOUTS then Manager.disable(err) end
        end
        return nil
    end
    if renderer.bridge.preview_pause and search and search.native and r.mdict.key == ":monokakido-search" then
        widget.htmlbox_widget.on_preview_ready = function()
            require("renderers/preview_preload").remember(d, body, doc, renderer.bridge.browser_major)
        end
    end
    Manager.timeouts = 0
    return widget
end

-- laying out the next result ahead ------------------------------------------------

Manager.PREFETCH_DELAY = 0.3 -- seconds after a result is shown
-- after a popup opens, so that the popup's own first refresh comes first
Manager.FIRST_PREFETCH_DELAY = 1
Manager.SEARCH_PREFETCH_DELAY = 0.5
Manager.RECENT_SEARCH_RESULTS = 2

local function release_widget(w)
    local box = w.htmlbox_widget
    if box and box.slot and box.slot.owner == box then box.slot.held = nil end
    w:free()
end

local function recent_index(dql, result)
    for i, p in ipairs(dql.mdict_recent or {}) do
        if p.r == result then return i end
    end
end

--- Frees the result laid out ahead for a popup, and stops laying it out.
function Manager.dropPrefetch(dql)
    local p = dql.mdict_prefetch
    if not p then return end
    dql.mdict_prefetch = nil
    p.dropped = true
    if p.job and not p.job.done and Manager.renderer then Manager.renderer:cancelJob(p.job) end
    if p.widget then
        release_widget(p.widget)
        p.widget = nil
    end
end

function Manager.releaseResults(dql)
    Manager.dropPrefetch(dql)
    for _, p in ipairs(dql.mdict_recent or {}) do release_widget(p.widget) end
    dql.mdict_recent = nil
end

--- The widget laid out ahead for result r, if it is the one (finishing it first if needed).
function Manager.takePrefetched(dql, r)
    if not dql then return nil end
    local recent = recent_index(dql, r)
    local p
    if recent then
        p = table.remove(dql.mdict_recent, recent)
    else
        p = dql.mdict_prefetch
        if not (p and p.r == r) then return nil end
        if p.job and not p.job.done and Manager.renderer then
            if not p.started then
                Manager.dropPrefetch(dql)
                return nil
            end
            Manager.renderer:finishJob(p.job)
        end
        dql.mdict_prefetch = nil
    end
    local w = p.widget
    if not w then return nil end
    local box = w.htmlbox_widget
    if box.renderer ~= Manager.renderer or p.width ~= dql.content_width
            or p.height ~= dql.definition_height or p.font ~= dql.dict_font_size then
        release_widget(w)
        return nil
    end
    if box.slot and box.slot.owner == box then box.slot.held = nil end
    box.background = false
    return w
end

local function is_web(r) return r and r.mdict and not r.mdict_note end

-- With one page (the Kindle's browser): the MDict result nearest to the shown one, in the
-- way the reader moves first.
local function nearest_web(dql, step)
    for _, dir in ipairs({ step, -step }) do
        local i = dql.dict_index + dir
        while dql.results[i] do
            if is_web(dql.results[i]) then return i end
            i = i + dir
        end
    end
end

--- Keeps the result the reader leaves so returning to it can reuse its rendered pages.
-- w: the widget, r: its result. Returns true when it is kept (else the caller frees it).
function Manager.keep(state, dql, w, r)
    local renderer = Manager.renderer
    local settings = state.settings or {}
    if settings.prefetch == false or not renderer then return false end
    local box = w and w.htmlbox_widget
    if not (box and r and dql.results) then return false end
    local shown = dql.results[dql.dict_index]
    if shown == r then return false end -- rebuilt at a new size
    if renderer.max_slots > 1 then
        local search = box.mode == "search" or box.mode == "search-pages"
        if not (renderer.bridge.android and search and not box.sound) then return false end
        local recent = dql.mdict_recent or {}
        dql.mdict_recent = recent
        -- The result being opened is taken out of the list after this update.
        if #recent >= Manager.RECENT_SEARCH_RESULTS and not recent_index(dql, shown) then
            release_widget(table.remove(recent, 1).widget)
        end
        box:stopWork()
        box.background = true
        if box.slot and box.slot.owner == box then box.slot.held = true end
        recent[#recent + 1] = { r = r, widget = w, width = dql.content_width,
            height = dql.definition_height, font = dql.dict_font_size }
        return true
    end
    local p = dql.mdict_prefetch
    if p and p.r == shown then return false end
    local index
    for i, x in ipairs(dql.results) do
        if x == r then index = i end
    end
    if not index then return false end
    Manager.dropPrefetch(dql)
    box:stopWork()
    if box.slot and box.slot.owner == box then box.slot.held = true end
    dql.mdict_prefetch = { r = r, index = index, widget = w, kept = true,
        width = dql.content_width, height = dql.definition_height, font = dql.dict_font_size }
    return true
end

--- After a popup shows a result: lays out the next one (in the direction the reader
-- moves) in the background, if it is an MDict result. With one page (the Kindle's
-- browser), the nearest MDict result instead, while another dictionary's result is shown.
function Manager.prefetch(state, dql)
    if dql.is_wiki or not dql.results or not dql.dict_index then return end
    local settings = state.settings or {}
    if settings.prefetch == false or settings.renderer == "mupdf" then return end
    local last = dql.mdict_last_index
    local delay = last and Manager.PREFETCH_DELAY or Manager.FIRST_PREFETCH_DELAY
    dql.mdict_last_index = dql.dict_index
    local step = (last and dql.dict_index < last) and -1 or 1
    local index = dql.dict_index + step
    if Manager.renderer and Manager.renderer.max_slots < 2 then
        -- the page belongs to the shown entry: what was kept or laid out ahead stays as it is
        if dql.mdict_widget then return end
        index = nearest_web(dql, step)
    end
    local r = index and dql.results[index]
    local p = dql.mdict_prefetch
    if p and p.r == r then return end
    Manager.dropPrefetch(dql)
    if not is_web(r) or recent_index(dql, r) then return end
    local renderer = Manager.get(state)
    if not (renderer and renderer.schedule) then return end
    if r.mdict.search and renderer.max_slots > 1 then
        if not last then
            delay = Manager.SEARCH_PREFETCH_DELAY
        elseif last ~= dql.dict_index and renderer.bridge.android then
            -- The reader is moving through results. Start preparing the next one
            -- as soon as the current result has been shown.
            delay = 0
        end
    end
    -- with one page, laying out ahead while an MDict result is shown would take its page
    if renderer.max_slots < 2 and dql.mdict_widget then return end
    local avoid = {}
    local shown = dql.mdict_widget and dql.mdict_widget.htmlbox_widget
    if shown and shown.slot then avoid[shown.slot.id] = true end
    p = { r = r, index = index, width = dql.content_width, height = dql.definition_height, font = dql.dict_font_size }
    dql.mdict_prefetch = p
    p.job = renderer:startJob(function()
        p.started = true
        local w, err = Manager.widget(state, dql, r, { definition = r.definition, avoid = avoid, background = true })
        if not w then return nil, err end
        local box = w.htmlbox_widget
        local ok, failure = pcall(box._pageBb, box, box.page_number)
        if not ok then
            release_widget(w)
            error(failure, 0)
        end
        if box.slot and box.slot.lost then
            release_widget(w)
            return nil, box.slot.lost
        end
        return w
    end, function(job)
        local w = job.ok and job.result or nil
        if p.dropped or dql.mdict_prefetch ~= p then
            if w then w:free() end
            return
        end
        p.job = nil
        p.widget = w
        if w and w.htmlbox_widget.slot then w.htmlbox_widget.slot.held = true end
        if not w and job.err and job.err ~= renderer.CANCELLED then
            logger.dbg("MDict: could not lay out the next result ahead:", job.err)
        end
    end, delay)
end

return Manager
