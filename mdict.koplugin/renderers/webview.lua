--[[--
Drives the pager in a WebView-like backend (the Android bridge, or the
Chromium bridge used on desktops and in tests) and turns it into pages.

A backend ("bridge") has: open(slot, w, h), load(slot, base, html, cache_root, files_json),
call(slot, id, op, args_json), poll(timeout_ms) -> json|nil, provide(rid, path),
capture(slot, id, ptr, w, h), close(slot), closeAll(), drain(), session(fn).

Each slot keeps one pager document loaded, so switching between the last few
dictionaries does not re-parse their stylesheets.

Work can also run as a background job (startJob): a coroutine whose waits for the
WebView yield instead of blocking, resumed by KOReader's scheduler, so the next
dictionary result can be laid out while the reader looks at the current one.
]]

local json = require("mdict/json")
local Document = require("renderers/document")

local WebRenderer = {}
WebRenderer.__index = WebRenderer
local PROBE_DOCUMENT = "\0search probe"

WebRenderer.MAX_SLOTS = 3
WebRenderer.JOB_STEP = 0.02 -- seconds between the steps of a background job
WebRenderer.CANCELLED = "cancelled"
WebRenderer.LOAD_TIMEOUT = 8
WebRenderer.OP_TIMEOUT = 8
WebRenderer.PROBE_TIMEOUT = 5 -- the whole batch; unfinished dictionaries remain visible
WebRenderer.CAPTURE_TIMEOUT = 6 -- more than the Java side waits (3 s): the page memory must outlive it
WebRenderer.PREVIEW_IDLE_TIMEOUT = 10 * 60
WebRenderer.SLOW_PREVIEW_CAPTURE_MS = 250

local monotonic = require("mdict/clock")

WebRenderer.clock = monotonic

-- Wall clock in milliseconds, to compare with the page's Date.now() (the clock module has
-- declared clock_gettime and struct timespec).
-- What _wait's polling returns when it is time to call on_wake.
local WAKE = setmetatable({}, { __tostring = function() return "wake" end })

local wall_ms
do
    local ffi = require("ffi")
    local ts = ffi.new("struct timespec")
    wall_ms = function()
        if ffi.C.clock_gettime(0, ts) ~= 0 then return nil end -- CLOCK_REALTIME
        return tonumber(ts.tv_sec) * 1000 + tonumber(ts.tv_nsec) / 1e6
    end
end

--- opts: bridge (required), resolve(dict_id, path) -> file path or nil,
--        logger (optional, with :dbg/:warn), max_slots,
--        schedule(seconds, fn) and unschedule(fn) for background jobs,
--        wake_at() -> clock time or nil, and on_wake(): called once that time has come while
--        the renderer waits for the WebView outside a background job (to show KOReader's
--        lookup message while the first result is laid out)
function WebRenderer.new(opts)
    local self = setmetatable({
        bridge = assert(opts.bridge, "bridge required"),
        resolve = opts.resolve or function() return nil end,
        wake_at = opts.on_wake and opts.wake_at or nil,
        on_wake = opts.on_wake,
        logger = opts.logger,
        max_slots = opts.max_slots or WebRenderer.MAX_SLOTS,
        schedule = opts.schedule,
        unschedule = opts.unschedule,
        slots = {},
        next_id = 0,
        events = {},
        serving = 0, -- seconds spent extracting resources the WebView asked for (see _wait)
        jobs = {}, -- coroutine -> job
        clock = 0,
        -- a slow backend (the Kindle's browser) can ask for more time
        load_timeout = opts.bridge.load_timeout or WebRenderer.LOAD_TIMEOUT,
        op_timeout = opts.bridge.op_timeout or WebRenderer.OP_TIMEOUT,
        capture_timeout = opts.bridge.capture_timeout or WebRenderer.CAPTURE_TIMEOUT,
    }, WebRenderer)
    -- What the browser can read (see Manager.documentSheets): from its version when the bridge
    -- knows it, so that even the first document gets the rewritten stylesheets;
    -- else from the pager, once a document is loaded.
    local major = opts.bridge.browser_major
    if major then self.has_round, self.has_selectors = major >= 125, major >= 88 end
    return self
end

function WebRenderer:_log(level, ...)
    -- KOReader's logger takes plain calls (logger.warn(...)), not method calls
    if self.logger and self.logger[level] then self.logger[level]("MDict WebView:", ...) end
end

function WebRenderer:_nextId()
    self.next_id = self.next_id + 1
    return self.next_id
end

function WebRenderer:_cancelPreviewExpiry(slot)
    local expire = slot.preview_expiry
    slot.preview_expiry = nil
    if expire and self.unschedule then self.unschedule(expire) end
end

-- Retire the slot object too, so a popup or a suspended job holding it sees the loss.
function WebRenderer:_forgetSlot(slot, reason)
    if not slot or self.slots[slot.id] ~= slot then return end
    self:_cancelPreviewExpiry(slot)
    self.slots[slot.id] = nil
    slot.key, slot.ready, slot.lost = nil, false, reason
    for i = #self.events, 1, -1 do
        if self.events[i].slot == slot.id then table.remove(self.events, i) end
    end
end

function WebRenderer:_closePreview(slot)
    if self.slots[slot.id] ~= slot then return end
    self:_forgetSlot(slot, "tab preview released")
    pcall(self.bridge.close, self.bridge, slot.id)
end

function WebRenderer:_releasePreview(slot, reuse)
    local renew_in = slot.renew_at and slot.renew_at - monotonic()
    if not (reuse and slot.key and slot.ready and not slot.renew and (not renew_in or renew_in > 0)) then
        return self:_closePreview(slot)
    end
    -- An older Android bridge still ages its WebView while paused.
    local idle = math.min(30, renew_in or 30)
    if self.bridge.preview_pauses_renewal then
        idle = self.PREVIEW_IDLE_TIMEOUT
        slot.preview_renew_in, slot.renew_at = renew_in, nil
    end
    slot.inline_article = nil
    if self.bridge.setPreviewPaused then self.bridge:setPreviewPaused(slot.id, true) end
    local function expire()
        if slot.preview_expiry == expire then self:_closePreview(slot) end
    end
    slot.preview_expiry = expire
    self.schedule(idle, expire)
end

function WebRenderer:_resetAndroidSlot(slot, err)
    if self.bridge.android and err == "timeout" and self.slots[slot.id] == slot then
        self:_forgetSlot(slot, err)
        self.bridge:close(slot.id)
    end
end

-- Handles one event; returns it when it is not a resource request.
function WebRenderer:_dispatch(raw)
    local ok, ev = pcall(json.decode, raw)
    if not ok or type(ev) ~= "table" then
        self:_log("warn", "bad event", raw)
        return nil
    end
    if ev.ev == "need" then
        local slot = self.slots[ev.slot]
        local file
        local t0 = monotonic()
        if slot and slot.preload_current then
            -- Idle preloads only read extracted assets through Android's cache.
            -- The implicit page icon is optional. Missing page assets require a fresh load.
            if ev.path ~= "favicon.ico" then slot.preload_missed = true end
        elseif slot and slot.probe_resource then
            local rok, res = pcall(slot.probe_resource, ev.path)
            if rok then file = res else self:_log("warn", "resolve failed", ev.path, res) end
        elseif slot and slot.dict_id then
            local rok, res = pcall(self.resolve, slot.dict_id, ev.path)
            if rok then file = res else self:_log("warn", "resolve failed", ev.path, res) end
        end
        self.bridge:provide(ev.rid, file or "")
        local dt = monotonic() - t0
        self.serving = self.serving + dt
        if slot and slot.trace then
            slot.trace.needs = (slot.trace.needs or 0) + 1
            slot.trace.need_ms = (slot.trace.need_ms or 0) + dt * 1000
        end
        return nil
    end
    if ev.ev == "slot_lost" then
        self:_forgetSlot(self.slots[ev.slot], ev.msg)
        self:_log("warn", "renderer lost", ev.msg)
        return nil
    elseif ev.ev == "error" then
        self:_log("warn", "renderer error", ev.msg)
    end
    return ev
end

-- An event that arrived while waiting for another one.
function WebRenderer:_stored(pred)
    for i, ev in ipairs(self.events) do
        if pred(ev) then
            table.remove(self.events, i)
            return ev
        end
    end
end

-- Handles one raw event for _wait: returns it when it is the awaited one,
-- or nil and an error for a fatal one. Others are kept for whoever waits for them.
function WebRenderer:_offer(raw, pred)
    local ev = self:_dispatch(raw)
    if not ev then return nil end
    if pred(ev) then return ev end
    if ev.ev == "error" and ev.fatal then return nil, ev.msg end
    if #self.events < 64 then self.events[#self.events + 1] = ev end
    return nil
end

--- The background job running this code, if any.
function WebRenderer:_job()
    local co = coroutine.running()
    return co and self.jobs[co] or nil
end

--- Waits for an event matching pred(ev), serving resource requests meanwhile.
-- Returns the event, or nil and "timeout". In a background job, it yields between
-- polls (and raises CANCELLED once the job is cancelled and nothing is pending).
-- Time spent extracting resources does not count: the WebView waits for them, and an entry
-- that needs hundreds of fonts not extracted yet (dictionaries that embed font subsets) took
-- longer than the timeout on an e-reader, which then gave up on the WebView.
function WebRenderer:_wait(pred, timeout, slot)
    local deadline = monotonic() + timeout
    local job = self:_job()
    local function result(ev, err)
        if job and job.cancelled then error(WebRenderer.CANCELLED, 0) end
        return ev, err
    end
    local function offer(raw)
        local served = self.serving
        local e, fatal = self:_offer(raw, pred)
        deadline = deadline + (self.serving - served)
        return e, fatal or (slot and slot.lost)
    end
    if slot and slot.lost then return result(nil, slot.lost) end
    local stored = self:_stored(pred)
    if stored then return result(stored) end
    while job and not job.sync do
        local ev, err = self.bridge:session(function()
            local slice_end = monotonic() + WebRenderer.JOB_STEP
            repeat
                local raw = self.bridge:poll(0)
                if not raw then return nil end
                local e, fatal = offer(raw)
                if e or fatal then return e, fatal end
            until monotonic() >= slice_end
        end)
        if ev or err then return result(ev, err) end
        if monotonic() >= deadline then return result(nil, "timeout") end
        coroutine.yield()
        if slot and slot.lost then return result(nil, slot.lost) end
        stored = self:_stored(pred)
        if stored then return result(stored) end
    end
    while true do
        -- (a bridge's session passes on two results: waking is told by the second)
        local ev, err = self.bridge:session(function()
            while true do
                local now = monotonic()
                local left = deadline - now
                if left <= 0 then return nil, "timeout" end
                local wake_at = self.wake_at and self.wake_at()
                if wake_at and now >= wake_at then return nil, WAKE end
                local ms = math.min(100, math.floor(left * 1000))
                if wake_at then ms = math.min(ms, math.floor((wake_at - now) * 1000) + 1) end
                local raw = self.bridge:poll(math.max(1, ms))
                if raw then
                    local e, fatal = offer(raw)
                    if e or fatal then return e, fatal end
                end
            end
        end)
        if err ~= WAKE then return result(ev, err) end
        -- (outside the bridge's session: KOReader's own JNI calls, such as an e-ink refresh,
        -- attach and detach the thread themselves). Its time does not count either.
        local t = monotonic()
        local ok, werr = pcall(self.on_wake)
        if not ok then self:_log("warn", "on_wake failed:", werr) end
        deadline = deadline + (monotonic() - t)
        -- (a hook that keeps saying it is due would spin: it gets one call)
        if self.wake_at and self.wake_at() and self.wake_at() <= monotonic() then self.wake_at = nil end
    end
end

--- Runs fn(job) as a background job, first after `delay` seconds. on_done(job) is called
-- when it ends, with job.ok and job.result (fn's first result) or job.err.
function WebRenderer:startJob(fn, on_done, delay)
    assert(self.schedule, "no scheduler for background jobs")
    local job = { on_done = on_done }
    job.co = coroutine.create(function()
        -- cancelled before it began: nothing to wait for
        if job.cancelled then error(WebRenderer.CANCELLED, 0) end
        job.started = true
        return fn(job)
    end)
    self.jobs[job.co] = job
    job.step = function()
        job.scheduled = false
        self:_resume(job)
        if not job.done then
            job.scheduled = true
            self.schedule(WebRenderer.JOB_STEP, job.step)
        end
    end
    job.scheduled = true
    self.schedule(delay or 0, job.step)
    return job
end

function WebRenderer:_resume(job)
    local ok, res, err = coroutine.resume(job.co)
    if coroutine.status(job.co) ~= "dead" then return end
    job.done = true
    self.jobs[job.co] = nil
    for _, s in pairs(self.slots) do
        if s.job == job then s.job = nil end
    end
    local preview = job.preview_slot
    if preview and self.slots[preview.id] == preview then
        self:_releasePreview(preview, ok and res == true and not job.cancelled)
    end
    if ok then
        job.ok, job.result, job.err = true, res, err
    else
        job.ok, job.err = false, res
        if res ~= WebRenderer.CANCELLED then self:_log("warn", "background job failed:", res) end
    end
    if job.on_done then job.on_done(job) end
end

--- Runs a job to its end now (blocking), e.g. when its result is wanted. Returns the job.
function WebRenderer:finishJob(job)
    if job.done then return job end
    if job.scheduled and self.unschedule then
        self.unschedule(job.step)
        job.scheduled = false
    end
    job.sync = true
    while not job.done do self:_resume(job) end
    return job
end

--- Stops a job at its next step: it raises CANCELLED once nothing it asked for is pending.
function WebRenderer:cancelJob(job)
    if not job.done then job.cancelled = true end
end

--- Runs a pager op on a slot and returns its result table (or nil, err).
function WebRenderer:op(slot_id, name, args, timeout)
    local id = self:_nextId()
    local slot = self.slots[slot_id]
    self.bridge:call(slot_id, id, name, json.encode(args or {}))
    local ev, err = self:_wait(function(e)
        return e.ev == "done" and e.id == id or e.ev == "error" and e.slot == slot_id and e.id == id
    end, timeout or self.op_timeout, slot)
    if not ev then return nil, err end
    if ev.ev == "error" then return nil, ev.msg end
    local r = ev.r
    if type(r) == "table" and r.error then return nil, r.error end
    if r == json.null then r = nil end
    return r
end

-- Keep the probe and its shared index files while an unused article slot can
-- be recycled. A page prepared for a nearby result takes precedence.
local function age(s)
    if s.key == PROBE_DOCUMENT then return s.used + 5e8 end
    return s.used + (s.held and 1e9 or 0)
end

-- Picks a slot for a document key: the one holding it, a free one, or the least recently used.
-- Slots in `avoid` (ids) and slots another job is using are left alone.
function WebRenderer:_slotFor(key, avoid)
    self.clock = self.clock + 1
    local job = self:_job()
    local free, lru, any
    for id = 1, self.max_slots do
        local s = self.slots[id]
        if not (s and (s.probe_resource or s.job and s.job ~= job)) and not (avoid and avoid[id]) then
            if s and s.key == key then
                s.used = self.clock
                s.job = job
                return s, true
            end
            if not s then
                free = free or id
            elseif not lru or age(s) < age(lru) then
                lru = s
            end
        elseif s and not s.probe_resource and (not any or age(s) < age(any)) and not (s.job and s.job ~= job) then
            any = s
        end
    end
    local s
    if free then
        s = { id = free }
        self.slots[free] = s
    else
        s = lru or any
        if not s then return nil end
    end
    s.key, s.used, s.ready, s.held = key, self.clock, false, nil
    s.job, s.dict_id = job, nil
    return s, false
end

-- Milliseconds since t0 (from monotonic()).
local function ms(t0) return math.floor((monotonic() - t0) * 1000 + 0.5) end

function WebRenderer:_sizeSlot(slot, w, h)
    if slot.w == w and slot.h == h then return true end
    local t = monotonic()
    self.bridge:open(slot.id, w, h)
    local ev, err = self:_wait(function(e) return e.ev == "opened" and e.slot == slot.id end, self.load_timeout, slot)
    if not ev then
        if slot.lost then return nil, err end
        self:_resetAndroidSlot(slot, err)
        self:_forgetSlot(slot, err)
        return nil, "open: " .. tostring(err)
    end
    slot.w, slot.h = w, h
    slot.trace.open = ms(t)
    return true
end

function WebRenderer:_loadSlot(slot, base, html, cache_root, files)
    local t = monotonic()
    slot.ready = false
    self.bridge:load(slot.id, base, html, cache_root, json.encode(files))
    local ev, err = self:_wait(function(e) return e.ev == "loaded" and e.slot == slot.id end, self.load_timeout, slot)
    if not ev then
        if slot.lost then return nil, err end
        self:_resetAndroidSlot(slot, err)
        slot.key = nil
        return nil, "load: " .. tostring(err)
    end
    slot.ready, slot.renew = true, nil
    slot.renew_at = ev.renewIn and monotonic() + ev.renewIn / 1000
    slot.trace.load = ms(t)
    return true
end

--- Queries the indexes using an empty document. It borrows one existing slot,
-- including on single-slot browsers. Each batch has its own resource URLs.
function WebRenderer:probeSearch(html, files, books, resolve, cached_roots)
    local slot, cached = self:_slotFor(PROBE_DOCUMENT)
    if not slot then return nil, "no free slot" end
    slot.trace = {}
    local ok, err = self:_sizeSlot(slot, 32, 32)
    if not ok then return nil, err end
    -- This document never captures a page, so the Android capture-age limit
    -- need not discard its warm search indexes.
    if not cached or not slot.ready or slot.renew then
        ok, err = self:_loadSlot(slot, "https://search-probe.mdict.local/", html, "", files)
        if not ok then return nil, err end
    end
    local path = "__probe__/" .. self:_nextId() .. "/"
    slot.probe_resource = function(resource)
        if resource:sub(1, #path) ~= path then return end
        local book, name = resource:sub(#path + 1):match("^(%d+)/([a-z][a-z0-9_%-]*)%.js$")
        if book then return resolve(tonumber(book), name) end
    end
    local timeout = self.PROBE_TIMEOUT
    local called, results, failure = pcall(self.op, self, slot.id, "probe", {
        books = books, resourcePath = "/" .. path, timeoutMs = timeout * 1000,
        cacheBytes = (self.bridge.kindle and 2 or 24) * 1024 * 1024,
        cachedRoots = self.bridge.cached_probe_files and cached_roots or nil,
        workers = self.bridge.cached_probe_files and not self.bridge.kindle and 6 or nil,
        exactPostings = self.bridge.exact_probe_postings,
        exactLemmas = self.bridge.exact_probe_lemmas,
    }, timeout + 1)
    slot.probe_resource = nil
    if not called or failure then
        self:_resetAndroidSlot(slot, failure)
        slot.ready = false
        return nil, called and failure or results
    end
    return results
end

--- Loads a query-free launcher into the spare preview slot, which pauses on release.
function WebRenderer:preloadPreview(doc, html, is_current, on_done)
    if not self.bridge.preview_pause or self.preview_preload or self.slots[self.max_slots + 1] then return end
    self.preview_preload = self:startJob(function(job)
        job.preload_current = is_current
        local slot = self:document(doc, 32, 32, nil, true)
        if not slot or slot.preload_missed then return end
        local ready = self:setEntry(slot, {
            html = html, writing = "horizontal",
            search = { kind = "monokakido", native = true, query = "", view = { mode = "equals" } },
        }, 0)
        return ready ~= nil and not slot.preload_missed
    end, function(job)
        self.preview_preload = nil
        if on_done then on_done(job) end
    end)
    return self.preview_preload
end

function WebRenderer:cancelPreviewPreload(discard)
    if self.preview_preload then self:cancelJob(self.preview_preload) end
    if not discard then return end
    local slot = self.slots[self.max_slots + 1]
    if not slot then return end
    if slot.job then self:cancelJob(slot.job) else self:_closePreview(slot) end
end

--- Makes sure a slot of size w x h (device pixels) holds the document for this dictionary.
-- doc: { dict_id, cache_root, stylesheets, fonts, user_css, lang, font_aliases, reload }
-- avoid: slot ids not to use (the one a shown entry is in).
-- preview: use the tab preview slot for this background job.
-- Returns the slot, or nil and an error. slot.trace collects timings until the entry is shown.
function WebRenderer:document(doc, w, h, avoid, preview)
    local t0 = monotonic()
    local html, key, files = Document.build(doc)
    key = doc.dict_id .. "\0" .. key
    if doc.search then key = key .. "\0search" end
    if doc.search_template then key = key .. "\0" .. doc.search_template end
    local slot, cached
    if preview then
        -- Reserve one WebView for tab captures outside the regular slot pool.
        local id, job = self.max_slots + 1, self:_job()
        slot = self.slots[id]
        if not job or (slot and slot.job) then return nil, "tab preview slot unavailable" end
        if slot and slot.preload_current and (slot.preload_missed or not slot.preload_current()) then
            self:_closePreview(slot)
            slot = nil
        end
        slot = slot or { id = id, preview = true }
        slot.preload_current = job.preload_current
        if slot.preview_renew_in then
            slot.renew_at = monotonic() + slot.preview_renew_in
            slot.preview_renew_in = nil
        end
        if slot.preview_expiry and self.bridge.setPreviewPaused then self.bridge:setPreviewPaused(id, false) end
        self:_cancelPreviewExpiry(slot)
        cached = slot.key == key and slot.cache_root == doc.cache_root
        slot.key, slot.cache_root, slot.job = key, doc.cache_root, job
        self.slots[id], job.preview_slot = slot, slot
    else
        slot, cached = self:_slotFor(key, avoid)
    end
    if not slot then return nil, "no free slot" end
    slot.trace = { doc = 0 }
    local ok, err = self:_sizeSlot(slot, w, h)
    if not ok then return nil, err end
    -- renew: the WebView asked for its document again, to load it into a new WebView. An old
    -- WebView is renewed too when it keeps one document, as a dictionary's links do.
    if slot.renew_at and monotonic() >= slot.renew_at then slot.renew = true end
    -- HKOUP installs its submit handler on the launcher element. Only reuse
    -- the document when setEntry can also reuse that same launcher.
    if doc.reload or (doc.search == "hkoup" and not doc.search_template)
            or not (cached and slot.ready and not slot.renew) then
        slot.dict_id = doc.dict_id
        ok, err = self:_loadSlot(slot, "https://" .. doc.dict_id .. ".mdict.local/", html, doc.cache_root, files)
        if not ok then return nil, err end
    end
    -- The preview checks the viewport size in its setEntry reply.
    if preview then
        slot.trace.doc = ms(t0)
        return slot
    end
    -- the viewport must have the requested size before laying out an entry
    local t = monotonic()
    for _ = 1, 20 do
        if slot.lost then return nil, slot.lost end
        local r = self:op(slot.id, "ping", {}, 2)
        if slot.lost then return nil, slot.lost end
        -- whether the WebView has CSS round(), and :is() and :where() (see Manager.documentSheets)
        if r and type(r.round) == "boolean" then self.has_round = r.round end
        if r and type(r.selectors) == "boolean" then self.has_selectors = r.selectors end
        if r and math.abs(r.w * r.dpr - w) <= 2 and math.abs(r.h * r.dpr - h) <= 2 then
            slot.dpr = r.dpr
            slot.trace.ping = ms(t)
            slot.trace.doc = ms(t0)
            return slot
        end
        local _, _ = self:_wait(function() return false end, 0.05)
    end
    return nil, "viewport size mismatch"
end

local function skipped_scripts(entry)
    local skip = entry.skip_scripts
    if entry.html and entry.html:find("data-mk-writing-source", 1, true) then
        -- This viewport controller needs GoldenDict's article containers.
        skip = { "native_vertical_viewport.js", unpack(skip or {}) }
    end
    return json.array(skip)
end

-- Load the selected row only after the export has finished matching. If the
-- article cannot be loaded, the row remains usable as a link.
function WebRenderer:_showInlineArticle(slot, result, view, change)
    if not (result and type(result.inlineHref) == "string" and slot.inline_article) then return end
    local ok, article = pcall(slot.inline_article, result.inlineHref)
    if not ok then self:_log("warn", "inline article lookup failed", article) end
    if not ok or not article then return end
    local shown, err = self:op(slot.id, "inlineArticle", {
        href = result.inlineHref,
        html = article.html,
        stylesheets = json.array(article.stylesheets),
        roundSheets = article.round_sheets,
        flatSheets = article.flat_sheets,
        scroll = view and view.scroll,
        page = view and view.page,
        writing = article.writing,
        trackInlinePage = (self.bridge.android or self.bridge.kindle) and true or nil,
        prepareFirstPage = change and change.prepareFirstPage,
        previewTab = change and change.previewTab,
        runScripts = article.run_scripts ~= false,
        skipScripts = skipped_scripts(article),
    })
    result.pageReady = shown and shown.pageReady
    result.inlinePageKey = shown and shown.inlinePageKey
    result.previewKey = shown and shown.previewKey
    if shown then
        if shown.searchView then result.searchView = shown.searchView end
        if shown.pages then
            result.pages, result.page, result.anchorPage = shown.pages, shown.page, shown.page
        end
    end
    if err then
        self:_log("warn", "could not show inline article", err)
        self:_resetAndroidSlot(slot, err)
    end
end

--- Lays out an entry. entry: { html, writing, pagination, anchor, article_link, zoom, eink, run_scripts, skip_scripts, clicks }
-- writing: "auto", "horizontal" or "vertical"; pagination: "auto", "columns" or "slices";
-- clicks: element paths from tap() to activate again (sections the reader opened).
-- topic_scroll: scroll offset to restore when reopening an Oxford topic list.
-- preview_tab: prepare the first page of this tab in the temporary preview document.
-- preview_matches: serialized Equals results from the visible search.
-- Returns { pages, vertical, mode, anchorPage, width, height } or nil, err.
function WebRenderer:setEntry(slot, entry, preview_tab, preview_matches)
    if slot.lost then return nil, slot.lost end
    local t0 = monotonic()
    local sent = wall_ms()
    slot.inline_article = entry.inline_article
    local r, err = self:op(slot.id, "setEntry", {
        html = entry.html,
        search = entry.search,
        articleLink = entry.article_link,
        writing = entry.writing or "auto",
        pagination = entry.pagination or "auto",
        clicks = json.array(entry.clicks),
        anchor = entry.anchor,
        topicScroll = entry.topic_scroll,
        zoom = entry.zoom or 1,
        eink = entry.eink and true or false,
        cacheSearchMatches = self.bridge.kindle and entry.search and entry.search.kind == "monokakido" or nil,
        warmEnds = self.bridge.android and self.schedule and not slot.preview and true or nil,
        previewTab = preview_tab,
        previewMatches = slot.preview and preview_matches or nil,
        runScripts = entry.run_scripts ~= false,
        skipScripts = skipped_scripts(entry),
    }, self.op_timeout)
    if not r then self:_resetAndroidSlot(slot, err) end
    local change = preview_tab ~= nil and { prepareFirstPage = true, previewTab = preview_tab } or nil
    self:_showInlineArticle(slot, r, entry.search and entry.search.view, change)
    if r and slot.lost then return nil, slot.lost end
    if r then
        slot.pages, slot.page_pending = r.pages, nil
        slot.page = r.pageReady and r.page or nil
        slot.search_rows = r.pageReady and r.searchView and r.searchView.rows or nil
        slot.inline_page_key = r.inlinePageKey
    end
    if slot.trace then
        slot.trace.entry = (slot.trace.entry or 0) + ms(t0)
        slot.trace.entry_js = r and r.ms
        slot.trace.layouts = (slot.trace.layouts or 0) + 1
        -- how long the op waited before the page ran it (the WebView busy with other work)
        local started = r and tonumber(r.startedAt)
        if started and sent then slot.trace.entry_queued = math.max(0, math.floor(started - sent + 0.5)) end
    end
    return r, err
end

function WebRenderer:showPage(slot, page)
    local r, err = self:op(slot.id, "showPage", { page = page })
    slot.page = r and r.page or nil
    slot.page_pending = r and r.pending or nil
    slot.search_rows = r and r.rows or nil
    slot.inline_page_key = r and r.inlinePageKey or nil
    if r and r.pages then slot.pages = r.pages end
    return r, err
end

--- Shows page n (0-based) and draws it into ptr (w*h RGBA). Returns true or nil, err.
-- Returns true or nil, err; with timings, a third result: { show, capture, wait, draw } in ms.
function WebRenderer:renderPage(slot, n, ptr)
    if slot.lost then return nil, slot.lost end
    local t0 = monotonic()
    local timing = {}
    if slot.page ~= n or slot.page_pending then
        local r, err = self:showPage(slot, n)
        if not r then return nil, err end
    end
    timing.show = ms(t0)
    local t = monotonic()
    local id = self:_nextId()
    self.bridge:capture(slot.id, id, ptr, slot.w, slot.h)
    local ev, err = self:_wait(function(e) return e.ev == "captured" and e.id == id end, self.capture_timeout, slot)
    if not ev then return nil, err end
    if not ev.ok then return nil, "capture failed" end
    -- A slow capture can eat up the time gained by keeping a preview WebView.
    if ev.renew or (slot.preview and ev.wait and ev.wait >= self.SLOW_PREVIEW_CAPTURE_MS) then slot.renew = true end
    timing.capture, timing.wait, timing.draw, timing.via = ms(t), ev.wait, ev.draw, ev.via
    timing.inline_page_key = slot.inline_page_key
    return true, nil, timing
end

function WebRenderer:selectSearch(slot, change)
    local r, err = self:op(slot.id, "selectSearch", change)
    if not r then self:_resetAndroidSlot(slot, err) end
    self:_showInlineArticle(slot, r, nil, change)
    if r and slot.lost then return nil, slot.lost end
    if r and r.handled then
        slot.pages, slot.page_pending = r.pages, nil
        slot.search_rows = r.pageReady and r.searchView and r.searchView.rows or nil
        slot.page = (r.reusedInlinePage or r.pageReady) and r.page or nil
        slot.inline_page_key = r.reusedInlinePage and change.inlinePageKey or r.inlinePageKey
    end
    return r, err
end

function WebRenderer:links(slot) return self:op(slot.id, "links") end

--- The link a tap at (x, y) is for, from a page's links ({ x0, y0, x1, y1, uri }...): one the tap
-- is on, else the nearest one at most `reach` away (a fingertip is wider than a small link,
-- such as a pronunciation icon an em wide). Returns the link and its distance, or nil.
function WebRenderer.linkAt(links, x, y, reach)
    local best, best_d
    for _, link in ipairs(links or {}) do
        local dx = math.max(link.x0 - x, 0, x - link.x1)
        local dy = math.max(link.y0 - y, 0, y - link.y1)
        local inside = x >= link.x0 and x < link.x1 and y >= link.y0 and y < link.y1
        local d = inside and 0 or math.sqrt(dx * dx + dy * dy)
        if d == 0 then return link, 0 end
        if d <= (reach or 0) and (not best_d or d < best_d) then best, best_d = link, d end
    end
    return best, best_d
end
function WebRenderer:textAt(slot, x0, y0, x1, y1) return self:op(slot.id, "textAt", { x0 = x0, y0 = y0, x1 = x1, y1 = y1 }) end
function WebRenderer:find(slot, term) return self:op(slot.id, "find", { term = term }) end
function WebRenderer:pageOfAnchor(slot, id)
    local r, err = self:op(slot.id, "pageOfAnchor", { id = id })
    if r and r.scrolled then slot.pages, slot.page, slot.page_pending = r.pages, r.page, nil end
    return r, err
end

--- A tap at (x, y) on the shown page. Returns { handled = false } when it did nothing,
-- { handled, same = true } when it was taken but changed nothing, { handled, jump = true, page }
-- when a script jumped to another part of the entry (page: its page, not shown yet), or
-- { handled, path, pages, page } when it changed the entry (which is laid out again). With
-- link, the tap is on a link and is handled only when one of the entry's scripts takes it over.
function WebRenderer:tap(slot, x, y, link)
    local r, err = self:op(slot.id, "tap", { x = x, y = y, link = link or nil })
    self:_showInlineArticle(slot, r)
    if r and slot.lost then return nil, slot.lost end
    if r and r.handled and not r.same and not r.jump then slot.pages, slot.page = r.pages, r.page end
    if r and r.ms then self:_log("dbg", "tap", json.encode(r.ms)) end
    return r, err
end

--- Forgets cached documents (e.g. after settings changed).
function WebRenderer:invalidate()
    for _, s in pairs(self.slots) do s.key, s.ready, s.held = nil, false, nil end
    local preview = self.slots[self.max_slots + 1]
    if preview and not preview.job then self:_closePreview(preview) end
end

function WebRenderer:close()
    for _, job in pairs(self.jobs) do
        job.cancelled = true
        if job.scheduled and self.unschedule then self.unschedule(job.step) end
    end
    self.jobs, self.preview_preload = {}, nil
    local preview = self.slots[self.max_slots + 1]
    if preview then self:_cancelPreviewExpiry(preview) end
    pcall(function() self.bridge:closeAll() end)
    self.slots = {}
    self.events = {}
end

return WebRenderer
