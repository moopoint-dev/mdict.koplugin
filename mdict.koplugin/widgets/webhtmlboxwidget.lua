--[[--
HtmlBoxWidget whose pages come from the WebView pager instead of MuPDF.

It keeps HtmlBoxWidget's interface (page_number, page_count, setPageNumber,
_render, freeBb, getLinkByPosition, updateHighlight, findText...), so
ScrollHtmlWidget and DictQuickLookup drive it unchanged. Coordinates from the
pager are device pixels relative to the box, as KOReader's are.
]]

local Blitbuffer = require("ffi/blitbuffer")
local Geom = require("ui/geometry")
local HtmlBoxWidget = require("ui/widget/htmlboxwidget")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local WebHtmlBoxWidget = HtmlBoxWidget:extend{
    renderer = nil, -- WebRenderer
    slot = nil, -- renderer slot holding this dictionary's document
    vertical = false,
    anchor_page = nil,
    page_cache_size = 3,
    avoid_slots = nil, -- renderer slot ids not to use (the shown entry's, when laying out ahead)
    label = nil, -- for the timing log
    background = false, -- laid out ahead, by a background job
    grey_pages = false, -- pages kept in 8-bit grey (a grey e-ink screen): a quarter of the memory
}

function WebHtmlBoxWidget:init()
    HtmlBoxWidget.init(self)
    -- Android can retain one more recently shown page alongside the one drawn ahead.
    if self.renderer.bridge.android then self.page_cache_size = 4 end
    self.page_cache = {}
    self.page_order = {}
    self.page_stale = {}
    self.links_cache = {}
end

--- Lays out an entry. doc: renderer document options; entry: { html, anchor, zoom, eink, writing }.
-- Returns true, or nil and an error (the caller then falls back to MuPDF).
function WebHtmlBoxWidget:loadEntry(doc, entry)
    self.doc, self.entry = doc, entry
    local ok, err = self:_layout()
    if not ok then return nil, err end
    self.page_number = self.anchor_page or 1
    self.shown_page, self.turn_step = nil, nil
    self:_dropPages()
    return true
end

-- Slots other popups still show are left alone when there is another: a nested popup
-- taking one would make the popup under it lay its entry out again (seconds for a long
-- entry) when the reader goes back to it and taps a link.
function WebHtmlBoxWidget:_avoid()
    local avoid = {}
    for id in pairs(self.avoid_slots or {}) do avoid[id] = true end
    for id, s in pairs(self.renderer.slots or {}) do
        local o = s.owner
        if o and o ~= self and not o.freed and not o.background then avoid[id] = true end
    end
    return avoid
end

function WebHtmlBoxWidget:_layout()
    self:_stopWarmingEnds()
    self:_clearTabPreviews()
    local slot, err = self.renderer:document(self.doc, self.dimen.w, self.dimen.h, self:_avoid())
    if not slot then return nil, err end
    local info
    info, err = self.renderer:setEntry(slot, self.entry)
    if not info then
        -- (the pager may still be busy with it: the next use loads the document again)
        slot.key, slot.ready = nil, false
        return nil, err
    end
    self.trace = self.trace or slot.trace
    slot.owner = self
    self.slot, self.slot_key = slot, slot.key
    if self.help_open then
        self.help_open = nil
        self:_dropPages()
    end
    self.page_count = math.max(1, info.pages or 1)
    self.vertical = info.vertical and true or false
    self.mode = info.mode
    self.scrollable = self.mode == "search" or self.mode == "topic"
    self.search_controls = info.searchControls
    self.has_preview_matches = info.hasPreviewMatches
    self.warm_ends = info.warmEnds
    if info.searchView and self.entry.search then self.entry.search.view = info.searchView end
    self.anchor_page = info.anchorPage and info.anchorPage >= 0 and info.anchorPage + 1 or nil
    self.scripts = info.scripts -- the entry's scripts may want taps on links
    return true
end

function WebHtmlBoxWidget:_updateSearchPages()
    if self.mode ~= "search-pages" or not self.slot.pages then return end
    local view = self.entry.search.view
    if view and self.slot.search_rows then view.rows = math.max(view.rows or 0, self.slot.search_rows) end
    local pages = math.max(self.page_number, self.slot.pages)
    if pages == self.page_count then return end
    self.page_count = pages
    if self.on_page_count_changed then self:on_page_count_changed() end
end

-- The pager is shared: another popup (a nested lookup) may have laid out
-- another entry since, or the slot may hold another dictionary now.
function WebHtmlBoxWidget:_ensure()
    if self.search_job and self.renderer:_job() ~= self.search_job then return end
    -- the next page may be being drawn in the background: let it finish first
    local job = self.page_job
    if job and not job.done and self.renderer:_job() ~= job then self.renderer:finishJob(job) end
    if self.slot and self.slot.owner == self and self.slot.key == self.slot_key then return true end
    local ok, err = self:_layout()
    if not ok then logger.warn("MDict: cannot restore entry:", err) end
    return ok
end

function WebHtmlBoxWidget:_dropPages()
    for _, bb in pairs(self.page_cache) do bb:free() end
    self.page_cache, self.page_order, self.page_stale = {}, {}, {}
    self.links_cache = {}
    self.find_index = nil
    self.inline_page_key = nil
end

function WebHtmlBoxWidget:setPageNumber(page)
    if self.search_job then return end
    if self.help_open and page ~= self.page_number then
        self.help_open = nil
        self:_dropPages()
    end
    return HtmlBoxWidget.setPageNumber(self, page)
end

-- Pages are kept by last use: turning back and forth stays on cached pages.
local function touch(order, n)
    for i = #order, 1, -1 do
        if order[i] == n then
            table.remove(order, i)
            break
        end
    end
    order[#order + 1] = n
end

function WebHtmlBoxWidget:_newPageBuffer()
    return Blitbuffer.new(self.dimen.w, self.dimen.h, self.grey_pages and Blitbuffer.TYPE_BB8 or Blitbuffer.TYPE_BBRGB32)
end

function WebHtmlBoxWidget:_capturePage(n, bb, slot)
    -- The renderer draws RGBA even when the cached page is greyscale.
    local target = self.grey_pages and Blitbuffer.new(self.dimen.w, self.dimen.h, Blitbuffer.TYPE_BBRGB32) or bb
    local called, ok, err, timing = pcall(self.renderer.renderPage, self.renderer, slot or self.slot, n - 1, target.data)
    if target ~= bb then
        if called and ok then bb:blitFrom(target, 0, 0, 0, 0, self.dimen.w, self.dimen.h) end
        target:free()
    end
    return called, ok, err, timing
end

function WebHtmlBoxWidget:_pageBb(n)
    local bb = self.page_cache[n]
    if bb and (not self.page_stale[n] or self.search_job) then
        touch(self.page_order, n)
        return bb
    end
    local ok, err = self:_ensure()
    -- (the background job _ensure let finish may have drawn it)
    bb = self.page_cache[n]
    if bb and not self.page_stale[n] then return bb end
    local cached = bb ~= nil
    if cached then logger.info("MDict: drawing page", n, "again: it was captured before the WebView had drawn it") end
    bb = bb or self:_newPageBuffer()
    local timing
    if ok then
        local called
        called, ok, err, timing = self:_capturePage(n, bb)
        if not called then
            if not cached then bb:free() end
            error(ok, 0)
        end
    end
    -- a page laid out ahead gets its links now (in the background job); a shown one just after
    if ok then
        self:_updateSearchPages()
        if self.background then self:_readLinks(n) end
    end
    if not ok then
        logger.warn("MDict: page render failed:", err)
        bb:fill(Blitbuffer.COLOR_WHITE)
    elseif self.trace and not self.trace.logged then
        self.trace.logged = true
        logger.info(self:_timingText(timing))
        -- the Kindle's: what the kernel said about the screen since the last entry (a moment
        -- later, so that the page is not held up)
        local bridge = self.renderer and self.renderer.bridge
        if bridge and bridge.screenNote then
            UIManager:scheduleIn(2, function()
                local screen = bridge.screenNote()
                if screen then logger.info("MDict: kernel e-ink messages: " .. screen) end
            end)
        end
    end
    -- captured before the WebView had drawn the page (after a picture viewer closes, that
    -- can take seconds on e-readers): shown if it is wanted now, and drawn again
    self.page_stale[n] = ok and (self.slot.page_pending or timing and timing.via == "timeout") or nil
    if n == 1 then self.inline_page_key = not self.page_stale[n] and timing and timing.inline_page_key or nil end
    touch(self.page_order, n)
    if cached then return bb end
    self.page_cache[n] = bb
    while #self.page_order > self.page_cache_size do
        local old = table.remove(self.page_order, 1)
        if old ~= n and self.page_cache[old] then
            self.page_cache[old]:free()
            self.page_cache[old], self.page_stale[old] = nil, nil
        end
    end
    return bb
end

function WebHtmlBoxWidget:_render(prepared)
    if self.bb then return end
    local n = self.page_number
    if self.search_controls and self.entry.search.view then self.entry.search.view.page = n - 1 end
    -- the way the reader turns pages
    local turned = self.shown_page and n ~= self.shown_page
    if turned then self.turn_step = n < self.shown_page and -1 or 1 end
    self.shown_page = n
    local page = prepared or self:_pageBb(n)
    -- the cached page stays clean; highlights go on a copy
    self.bb = page:copy()
    if self.highlight_text_selection and self.highlight_rects then
        for _, rect in ipairs(self.highlight_rects) do
            self.bb:darkenRect(rect.x, rect.y, rect.w, rect.h, self.highlight_lighten_factor)
        end
    end
    if self.search_job then return end
    self:_warmEnds()
    self:_prepareSearchTabs()
    -- render the next page (in the way the reader turns) while the reader looks at this one
    local nxt = n + (self.turn_step or 1)
    local function next_page()
        -- A turn can finish this job itself. In that case draw the page this job was
        -- scheduled for, before _pageBb checks the cache again.
        -- Preparing another page scrolls the WebView and closes a help tooltip.
        if not self.freed and not self.help_open and (self.page_number == n or self.page_number == nxt)
                and nxt >= 1 and nxt <= self.page_count and (not self.page_cache[nxt] or self.page_stale[nxt])
                and self.slot and self.slot.owner == self then
            self:_pageBb(nxt)
        end
    end
    if self.renderer.schedule then
        -- in the background, so taps meanwhile are not held up; a page shown before the
        -- WebView had drawn it is drawn again first
        if not (self.page_job and not self.page_job.done) then
            local stale, shown = self.page_stale[n], self.bb
            local bridge = self.renderer.bridge
            -- Kindle keeps its usual delay when opening or redrawing an article. Start
            -- the next capture immediately after a page turn, using the same browser slot.
            local early = bridge.android or (bridge.kindle and turned)
            local capture_ahead = early and not self.help_open and nxt >= 1 and nxt <= self.page_count
                and (not self.page_cache[nxt] or self.page_stale[nxt])
            local delay = stale and 0.5 or (capture_ahead and 0 or 0.3)
            local job
            job = self.renderer:startJob(function()
                if stale then return self:_redraw(n) end
                if self.page_number == n then self:_readLinks(n) end
                next_page()
            end, function()
                if self.page_job == job then self.page_job = nil end
                if not (stale and job.ok and job.result) then return end
                -- shown after whatever let the job finish is done
                UIManager:nextTick(function()
                    if self.freed or self.bb ~= shown or self.page_number ~= n then return end
                    self:freeBb()
                    self:_render()
                    UIManager:setDirty(self.dialog, function() return "partial", self.dimen end)
                end)
            end, delay)
            self.page_job = job
        end
    elseif not self._prefetch or turned then
        -- A quick page turn can leave a callback queued for the previous page.
        if self._prefetch then UIManager:unschedule(self._prefetch) end
        self._prefetch = function()
            self._prefetch = nil
            if not self.freed then self:_readLinks(n) end
            next_page()
        end
        UIManager:scheduleIn(0.3, self._prefetch)
    end
end

function WebHtmlBoxWidget:_warmEnds()
    if not self.warm_ends or self.warm_ends_job or self.background or self.page_stale[self.page_number]
            or self.entry.search.view.mode ~= "equals" then return end
    local renderer, slot, key = self.renderer, self.slot, self.slot_key
    -- Give the first paint and any page capture ahead a chance to finish.
    self.warm_ends_job = renderer:startJob(function(job)
        while not (job.cancelled or self.freed or self.background) and slot.owner == self
                and renderer.slots[slot.id] == slot and slot.key == key do
            if not self.page_job then
                local r = renderer:op(slot.id, "warmEnds")
                if not (r and r.more) then
                    self.warm_ends = nil
                    return
                end
            end
            coroutine.yield()
        end
    end, function(job)
        if self.warm_ends_job == job then self.warm_ends_job = nil end
    end, 0.8)
end

function WebHtmlBoxWidget:_stopWarmingEnds()
    if not self.warm_ends_job then return end
    self.renderer:cancelJob(self.warm_ends_job)
    self.warm_ends_job = nil
end

function WebHtmlBoxWidget:_prepareSearchTabs()
    local renderer = self.renderer
    local search = self.entry.search
    local view = search and search.view
    if self.background or self.tab_preview_job or self.page_stale[self.page_number]
            or not (renderer.bridge.android and renderer.schedule and self.search_controls
                and self.doc.search == "monokakido" and view and view.mode == "equals") then return end

    local previews, tabs = self.tab_previews or {}, {}
    for _, tab in ipairs(self.search_controls.tabs) do
        if (tab.label == "Phrase" or tab.label == "Example") and tab.count == 1 and not tab.selected
                and previews[tab.id] == nil then
            tabs[#tabs + 1] = tab.id
            if #tabs == 2 then break end
        end
    end
    if #tabs == 0 then return end
    self.tab_previews = previews
    local active_slot, active_key = self.slot, self.slot_key
    local page
    self.tab_preview_job = renderer:startJob(function(job)
        while self.search_job and not job.cancelled do coroutine.yield() end
        if job.cancelled or active_slot.owner ~= self or active_slot.key ~= active_key then return end
        local snapshot
        if self.has_preview_matches then
            snapshot = renderer:op(active_slot.id, "previewMatches", { query = search.query }, 0.25)
        end
        local slot = renderer:document(self.doc, self.dimen.w, self.dimen.h, nil, true)
        if not slot then return end
        -- A warm preview document can lay out alongside the next-page capture.
        -- Give that capture priority over a fresh search runtime's startup.
        while self.search_job or (slot.trace.load and self.page_job) do
            if job.cancelled then return end
            coroutine.yield()
        end
        local entry = {}
        for k, v in pairs(self.entry) do entry[k] = v end
        entry.search = {
            kind = search.kind, native = search.native, query = search.query,
            view = { mode = view.mode, exactCase = view.exactCase, scope = tabs[1] },
        }
        local ready = renderer:setEntry(slot, entry, tabs[1], snapshot and snapshot.matches)
        if not ready or math.abs((ready.width or 0) - self.dimen.w) > 2
                or math.abs((ready.height or 0) - self.dimen.h) > 2 then return end
        local captured = false
        for _, tab in ipairs(tabs) do
            while self.search_job do
                if job.cancelled then return end
                coroutine.yield()
            end
            if job.cancelled or slot.lost then return end
            previews[tab] = false -- attempt each tab once per lookup
            if self.entry.search.view.scope ~= tab then
                if not ready.searchView or ready.searchView.scope ~= tab then
                    ready = renderer:selectSearch(slot, { tab = tab, prepareFirstPage = true, previewTab = tab })
                    if not ready then return end
                end
                if ready.pageReady and ready.previewKey then
                    page = self:_newPageBuffer()
                    local called, ok, _, timing = self:_capturePage(1, page, slot)
                    if not called then error(ok, 0) end
                    if ok and not slot.page_pending and not (timing and timing.via == "timeout") then
                        previews[tab] = { bb = page, key = ready.previewKey }
                        captured = true
                    else
                        page:free()
                    end
                    page = nil
                end
            end
        end
        if captured and self.on_preview_ready then
            local remember = self.on_preview_ready
            self.on_preview_ready = nil
            remember()
        end
        return captured
    end, function(job)
        if page then page:free() end
        if self.tab_preview_job == job then self.tab_preview_job = nil end
    end, 0.1)
end

function WebHtmlBoxWidget:_clearTabPreviews()
    if self.tab_preview_job then
        self.renderer:cancelJob(self.tab_preview_job)
        self.tab_preview_job = nil
    end
    for _, preview in pairs(self.tab_previews or {}) do
        if preview then preview.bb:free() end
    end
    self.tab_previews = nil
end

-- Draws shown page n again after it was captured too early. True once it is right.
function WebHtmlBoxWidget:_redraw(n)
    for _ = 1, 2 do
        if self.freed or self.page_number ~= n or not self.page_stale[n] then return false end
        self:_pageBb(n)
        if not self.page_stale[n] then return true end
    end
    return false
end

local function marks(t)
    if type(t) ~= "table" then return "" end
    local keys = {}
    for k, v in pairs(t) do
        if k ~= "total" and type(v) == "number" and v > 0 then keys[#keys + 1] = k end
    end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. " " .. t[k] end
    return #parts > 0 and " [" .. table.concat(parts, ", ") .. "]" or ""
end

-- One log line on where the time to show an entry went (milliseconds).
function WebHtmlBoxWidget:_timingText(page)
    local t = self.trace
    local doc = {}
    for _, k in ipairs({ "open", "load", "ping" }) do
        if t[k] then doc[#doc + 1] = k .. " " .. t[k] end
    end
    -- (the pager's own total for the entry: the rest of `entry` is the WebView's other work,
    -- such as styling a new document, before the pager gets to run)
    local js = type(t.entry_js) == "table" and tonumber(t.entry_js.total)
    local inner = {}
    if js then inner[#inner + 1] = "pager " .. js end
    if t.entry_queued then inner[#inner + 1] = "queued " .. t.entry_queued end
    local text = string.format("MDict: %s laid out in %d ms%s: document %d%s, entry %d%s%s",
        self.label or "entry", t.total or 0, self.background and " (ahead)" or "",
        t.doc or 0, #doc > 0 and " (" .. table.concat(doc, ", ") .. ")" or "",
        t.entry or 0, #inner > 0 and " (" .. table.concat(inner, ", ") .. ")" or "", marks(t.entry_js))
    if t.needs then
        text = text .. string.format(", %d resources in %.0f", t.needs, t.need_ms or 0)
    end
    if (t.layouts or 1) > 1 then text = text .. ", laid out twice" end
    if page then
        text = text .. string.format("; page 1 in %d (show %d, capture %d: waited %s %s, drew %s)",
            page.show + page.capture, page.show, page.capture, tostring(page.wait), tostring(page.via),
            tostring(page.draw))
    end
    -- the Kindle's: how much memory is left
    local bridge = self.renderer and self.renderer.bridge
    local note = bridge and bridge.memoryNote and bridge.memoryNote()
    if note then text = text .. "; memory " .. note end
    return text
end

function WebHtmlBoxWidget:getSinglePageHeight()
    return nil
end

--- Stops drawing pages ahead (the widget is put aside, its pages kept).
function WebHtmlBoxWidget:stopWork()
    self:freeBb()
    self:_stopWarmingEnds()
    self:_clearTabPreviews()
    if self.search_job then self.renderer:cancelJob(self.search_job) end
    if self._prefetch then
        UIManager:unschedule(self._prefetch)
        self._prefetch = nil
    end
    if self.page_job then
        self.renderer:cancelJob(self.page_job)
        self.page_job = nil
    end
end

function WebHtmlBoxWidget:free()
    self:_unscheduleSound()
    self.sound = nil
    self:stopWork()
    self:_dropPages()
    self.freed = true
end

-- links ------------------------------------------------------------------------

function WebHtmlBoxWidget:_links()
    local n = self.page_number
    if not self.links_cache[n] then
        if not self:_ensure() then return {} end
        self.renderer:showPage(self.slot, n - 1)
        self:_updateSearchPages()
        local links, err = self.renderer:links(self.slot)
        if not links then
            -- not kept: a page whose links could not be read once would ignore taps on them
            logger.warn("MDict: cannot read the links of page", n, err)
            return {}
        end
        self.links_cache[n] = links
    end
    return self.links_cache[n]
end

-- How far from a link a tap may land and still be for it: 2.5 mm. A fingertip is wider than a
-- small link: taps on the right of 新明解国語辞典's pronunciation icons (an em wide) landed a few
-- pixels past them on a Clear7 and turned to the previous result instead.
WebHtmlBoxWidget.LINK_REACH_MM = 2.5

function WebHtmlBoxWidget:_linkReach()
    local ok, Device = pcall(require, "device")
    local dpi = ok and Device.screen and Device.screen.getDPI and Device.screen:getDPI() or 160
    return dpi * WebHtmlBoxWidget.LINK_REACH_MM / 25.4
end

-- Reads the links of page n ahead of a tap, while the pager still shows it: a tap read them
-- itself, and on a Clear7 the first tap on a pronunciation icon waited seconds for them while the
-- next result was being laid out ahead (the WebView does one thing at a time).
function WebHtmlBoxWidget:_readLinks(n)
    if self.links_cache[n] or self.freed or not (self.slot and self.slot.owner == self) then return end
    if self.slot.page ~= n - 1 then return end
    local links = self.renderer:links(self.slot)
    if links and not self.freed then self.links_cache[n] = links end
end

function WebHtmlBoxWidget:getLinkByPosition(pos)
    return require("renderers/webview").linkAt(self:_links(), pos.x, pos.y, self:_linkReach())
end

function WebHtmlBoxWidget:onTapText(arg, ges)
    local pos = self:getPosFromAbsPos(ges.pos)
    if not pos then
        logger.info("MDict: tap outside the entry at", ges.pos.x, ges.pos.y)
        return
    end
    if self.search_job then return true end
    -- Scrollable results and HKOUP's floating script switch can have
    -- controls over result links. Offer the tap to the visible control first.
    local offer_controls = self.scrollable or self.search_controls and self.doc.search == "hkoup"
    if offer_controls and self:_tapEntry(pos) then return true end
    if not G_reader_settings:isFalse("tap_to_follow_links") then
        local link, away = self:getLinkByPosition(pos)
        -- (for reports of taps that missed: where it was, and what the page's links are; taps
        -- right on a link only at debug level)
        local log = (link and (away or 0) == 0) and logger.dbg or logger.info
        log(string.format("MDict: tap at %d,%d on page %d: %s", math.floor(pos.x), math.floor(pos.y), self.page_number,
            link and ("link " .. tostring(link.uri) .. (away and away > 0 and string.format(" (%d px away)", math.floor(away + 0.5)) or ""))
            or ("no link (" .. #(self.links_cache[self.page_number] or {}) .. " on the page)")))
        if link and require("mdict/html").soundPath(link.uri) and self.html_link_tapped_callback then
            -- A sound link is KOReader's to play, as in MDict apps: not first offered to the entry's
            -- scripts, which waits for the WebView, and it may be laying out the next result
            -- (seconds on a Clear7 before the sound played).
            self.html_link_tapped_callback(link)
            return true
        end
        if link then
            -- a place in the same entry (bword://#x: one written as entry://#x elsewhere)
            local anchor = link.uri and (link.uri:match("^#(.+)$") or link.uri:match("^bword://#(.+)$"))
            if anchor then
                -- a script of the entry may take the link over (a button that also opens its section)
                if self.scripts and self:_tapEntry(pos, true) then return true end
                local r = self:_ensure() and self.renderer:pageOfAnchor(self.slot, anchor)
                if r and r.scrolled then return self:_showEntryChange(r) end
                if r and r.page and r.page >= 0 and self.on_page_jump then
                    self.on_page_jump(r.page + 1)
                end
                return true
            end
            -- a script of the entry may take the link over (a picture that opens a viewer)
            if self.scripts and self:_tapEntry(pos, true) then return true end
            if self.html_link_tapped_callback then
                self.html_link_tapped_callback(link)
                return true
            end
        end
    end
    if not offer_controls then return self:_tapEntry(pos) end
end

-- A tap on something interactive in the entry (an expandable section): the
-- pager activates it and lays the entry out again. Other taps turn pages.
-- With link, the tap is on a link, and only taken when a script of the entry wants it.
function WebHtmlBoxWidget:_tapEntry(pos, link)
    if not self:_ensure() then return end
    if self.slot.page ~= self.page_number - 1 then
        self.renderer:showPage(self.slot, self.page_number - 1)
    end
    local res = self.renderer:tap(self.slot, math.floor(pos.x), math.floor(pos.y), link)
    if not (res and res.handled) then return end
    if res.stop then
        -- the player drawn playing: its sound stops
        require("renderers/manager").stopSound()
        self:_endSound(true, res.box)
        return true
    end
    local sounds = type(res.sounds) == "table" and res.sounds or {}
    if sounds[1] and self.html_link_tapped_callback then
        -- a sound the entry plays (an audio player, or a button whose script plays one): played
        -- as a sound:// link is, from the first of its sources there is
        local before = self:_audioState()
        local started = self.html_link_tapped_callback({ uri = "mdict-sound://" .. sounds[1], sources = sounds })
        if res.player then
            if started then self:_soundStarted(before and before.serial or 0, res.box)
            else self:_endSound(true, res.box) end
        end
    end
    if res.same then return true end
    if res.jump then
        -- a script jumped to another part of the entry: the pages stay as they are
        if res.page and res.page >= 0 and self.on_page_jump then self.on_page_jump(res.page + 1) end
        return true
    end
    if res.path then
        self.entry.clicks = self.entry.clicks or {}
        table.insert(self.entry.clicks, res.path)
    end
    return self:_showEntryChange(res)
end

function WebHtmlBoxWidget:scrollPane(direction)
    if not self:_ensure() then return end
    local res = self.renderer:op(self.slot.id, "scrollPane", { direction = direction })
    if res and res.handled then return self:_showEntryChange(res) end
end

local function inline_search_change(box, change)
    local slot = box.slot
    local page_key = slot and slot.owner == box and slot.key == box.slot_key
        and box.page_cache[1] and not box.page_stale[1] and box.inline_page_key
    if not box:_ensure() then return end
    return {
        tab = change.tab, mode = change.mode, exactCase = change.exactCase,
        keepInlineArticle = true, prepareFirstPage = true,
        inlinePageKey = slot == box.slot and page_key or nil,
    }
end

function WebHtmlBoxWidget:selectSearch(change, on_changed)
    if self.freed or self.search_job then return end
    local renderer = self.renderer
    local function show(res, page, stale)
        if not (res and res.handled) then return end
        self:_showEntryChange(res, page, stale)
        if on_changed then on_changed() end
        return true
    end
    if not (renderer.bridge.android and renderer.schedule and self.doc.search == "monokakido") then
        if renderer.bridge.kindle and self.doc.search == "monokakido" then
            change = inline_search_change(self, change)
            if not change then return end
        elseif not self:_ensure() then
            return
        end
        local res, err = renderer:selectSearch(self.slot, change)
        if err then logger.warn("MDict: could not change search controls:", err) end
        return show(res)
    end

    -- Pending index loads are shared with the requested mode.
    self:_stopWarmingEnds()
    if change.tab == nil then self:_clearTabPreviews() end
    -- Discard an unstarted prefetch. Let an in-flight one drain before changing
    -- the same WebView, so it cannot scroll the new results after the switch.
    local prefetch = self.page_job
    if prefetch and not prefetch.done then
        renderer:cancelJob(prefetch)
        if not prefetch.started then renderer:finishJob(prefetch) end
    end
    local slot, page, stale
    self.search_job = renderer:startJob(function(job)
        while prefetch and not prefetch.done and not job.cancelled do coroutine.yield() end
        if job.cancelled then return end
        local options = inline_search_change(self, change)
        if not options then return end
        slot = self.slot
        slot.job = job
        local previews = self.tab_previews
        local preview = previews and previews[change.tab]
        options.previewTab = preview and change.tab or nil
        local res, err = renderer:selectSearch(slot, options)
        if not (res and res.handled) then return res, err end
        if res.reusedInlinePage then return res end

        if preview then
            previews[change.tab] = false
            if res.pageReady and res.previewKey == preview.key then
                page = preview.bb
                return res
            end
            preview.bb:free()
        end

        -- Keep the previous page and header visible until the new one is drawn.
        page = self:_newPageBuffer()
        local called, ok, capture_err, timing = self:_capturePage((res.page or 0) + 1, page)
        if not called then error(ok, 0) end
        if not ok then return nil, capture_err end
        res.page = slot.page or res.page
        stale = slot.page_pending or timing and timing.via == "timeout"
        res.inlinePageKey = not stale and timing and timing.inline_page_key or nil
        return res
    end, function(job)
        self.search_job = nil
        if not (job.cancelled or self.freed) and job.ok and show(job.result, page, stale) then return end
        if page then page:free() end
        if slot and (job.cancelled or not job.ok or not job.result) then
            -- The browser may already have changed modes. Restore the previous
            -- view from the entry the next time this widget needs the slot.
            slot.key, slot.ready = nil, false
        end
        if not job.cancelled and job.err then logger.warn("MDict: could not change search controls:", job.err) end
    end)
    local current = self.slot
    if current and current.owner == self and renderer.slots[current.id] == current then
        current.job = self.search_job
    end
end

function WebHtmlBoxWidget:_showEntryChange(res, prepared, stale)
    if res.searchView and self.entry.search then self.entry.search.view = res.searchView end
    if res.searchControls then
        self.search_controls = res.searchControls
        self.has_preview_matches = res.hasPreviewMatches
    end
    if res.topicScroll then self.entry.topic_scroll = res.topicScroll end
    local page_key, links = res.inlinePageKey, nil
    if res.reusedInlinePage then
        -- Keep the first image and its link coordinates. Other pages can be
        -- prepared again for the result after the reader switches modes.
        prepared, links = self.page_cache[1], self.links_cache[1]
        self.page_cache[1] = nil
        page_key = self.inline_page_key
    end
    self:_dropPages()
    self.help_open = res.helpOpen
    self.page_count = math.max(1, res.pages or 1)
    self.anchor_page = nil
    self:clearHighlight()
    self.page_number = (res.page or 0) + 1
    if prepared then
        self.page_cache[self.page_number] = prepared
        self.page_order[1] = self.page_number
        self.page_stale[self.page_number] = stale or nil
        self.links_cache[self.page_number] = links
        if self.page_number == 1 then self.inline_page_key = page_key end
        self:_updateSearchPages()
    end
    if self.on_relayout then
        self.on_relayout(prepared)
    else
        self:freeBb()
        self:_render(prepared)
        UIManager:setDirty(self.dialog, function() return "partial", self.dimen end)
    end
    return true
end

-- sounds -------------------------------------------------------------------------
-- An audio player of the entry plays its sound through KOReader (see Manager.playSound).
-- Meanwhile the pager draws it playing, with a stop button and the progress, and the page is
-- drawn again every SOUND_TICK seconds, the screen refreshing the player's box only.

WebHtmlBoxWidget.SOUND_TICK = 1
-- ticks to wait for a sound to start (it may be downloaded first, or wait for Wi-Fi)
WebHtmlBoxWidget.SOUND_START_TICKS = 15

function WebHtmlBoxWidget:_audioState()
    local ok, state = pcall(require("renderers/manager").audioState)
    return ok and state or nil
end

-- Whether the popup shows this widget.
function WebHtmlBoxWidget:_shown()
    local shw = not self.freed and self.dialog and self.dialog.shw_widget
    return shw and shw.htmlbox_widget == self or false
end

-- The pager holds this widget's entry, showing its current page.
function WebHtmlBoxWidget:_holdsEntry()
    if not (self.slot and self.slot.owner == self and self.slot.key == self.slot_key) then return false end
    if not self:_ensure() then return false end
    if self.slot.page ~= self.page_number - 1 then
        local r = self.renderer:op(self.slot.id, "showPage", { page = self.page_number - 1 })
        self.slot.page = r and r.page or nil
    end
    return true
end

-- Draws the shown page again and refreshes box (device pixels in the page), or all of it.
function WebHtmlBoxWidget:_redrawShown(box)
    local n = self.page_number
    if self.page_cache[n] then
        self.page_cache[n]:free()
        self.page_cache[n], self.page_stale[n] = nil, nil
    end
    self:freeBb()
    self:_render()
    local d = self.dimen
    local region = d
    if box and d.x and d.y then
        local pad = 4
        local x0, y0 = math.max(0, box.x0 - pad), math.max(0, box.y0 - pad)
        local x1, y1 = math.min(d.w, box.x1 + pad), math.min(d.h, box.y1 + pad)
        if x1 > x0 and y1 > y0 then region = Geom:new{ x = d.x + x0, y = d.y + y0, w = x1 - x0, h = y1 - y0 } end
    end
    UIManager:setDirty(self.dialog, function() return "ui", region end)
end

function WebHtmlBoxWidget:_soundStarted(after, box)
    self:_unscheduleSound()
    self.sound = { after = after, ticks = 0, box = box }
    -- the player drawn playing at once
    if self:_shown() then self:_redrawShown(box) end
    self:_scheduleSound()
end

function WebHtmlBoxWidget:_scheduleSound()
    self._sound_tick = function() self:_soundTick() end
    UIManager:scheduleIn(WebHtmlBoxWidget.SOUND_TICK, self._sound_tick)
end

function WebHtmlBoxWidget:_unscheduleSound()
    if self._sound_tick then
        UIManager:unschedule(self._sound_tick)
        self._sound_tick = nil
    end
end

function WebHtmlBoxWidget:_soundTick()
    self._sound_tick = nil
    local s = self.sound
    if not s or self.freed then return end
    -- the reader went to another result or closed the popup (which stopped the sound)
    if not self:_shown() then return self:_endSound(false) end
    local st = self:_audioState()
    if st and not s.serial and st.serial > s.after then s.serial = st.serial end
    s.ticks = s.ticks + 1
    local on
    if s.serial then
        on = st and st.serial == s.serial and st.status ~= 0
    else
        on = s.ticks <= WebHtmlBoxWidget.SOUND_START_TICKS
    end
    if not on then return self:_endSound(true, s.box) end
    if self:_holdsEntry() then
        local playing = s.serial and st.status == 2
        local r = self.renderer:op(self.slot.id, "player",
            { playing = true, pos = playing and st.pos or 0, dur = playing and st.dur or 0 })
        if r and r.box then s.box = r.box end
        self:_redrawShown(r and r.box)
    end
    self:_scheduleSound()
end

--- The player is no longer drawn playing (its sound ended or was stopped). Pages captured with
-- it drawn are dropped; the shown one is drawn again when redraw is true.
function WebHtmlBoxWidget:_endSound(redraw, box)
    self:_unscheduleSound()
    self.sound = nil
    local holds = self:_holdsEntry()
    if holds then
        local r = self.renderer:op(self.slot.id, "player", { playing = false })
        box = box or (r and r.box)
    end
    redraw = redraw and holds and self:_shown()
    for n, bb in pairs(self.page_cache) do
        if not (redraw and n == self.page_number) then
            bb:free()
            self.page_cache[n], self.page_stale[n] = nil, nil
        end
    end
    self.links_cache = {}
    if redraw then
        self:_redrawShown(box)
    else
        self:freeBb()
    end
end

-- text selection -----------------------------------------------------------------

local function to_rects(list)
    local rects = {}
    for _, r in ipairs(list or {}) do
        rects[#rects + 1] = Geom:new{ x = r.x0, y = r.y0, w = r.x1 - r.x0, h = r.y1 - r.y0 }
    end
    return rects
end

function WebHtmlBoxWidget:updateHighlight()
    if self.hold_start_pos and self.hold_end_pos and self:_ensure() then
        if self.slot.page ~= self.page_number - 1 then
            local r = self.renderer:op(self.slot.id, "showPage", { page = self.page_number - 1 })
            self.slot.page = r and r.page or nil
        end
        local s, e = self.hold_start_pos, self.hold_end_pos
        local res = self.renderer:textAt(self.slot, math.floor(s.x), math.floor(s.y), math.floor(e.x), math.floor(e.y))
        local text = res and res.text or ""
        if text == "" then text = nil end
        local rects = text and to_rects(res.rects) or nil
        local changed = text ~= self.highlight_text or #(rects or {}) ~= #(self.highlight_rects or {})
        self.highlight_rects, self.highlight_text = rects, text
        return changed
    end
    local changed = self.highlight_rects ~= nil
    self.highlight_rects, self.highlight_text = nil, nil
    return changed
end

-- find in definition ----------------------------------------------------------------

function WebHtmlBoxWidget:findText(text)
    if not text or text == "" then return false end
    self.search_term = text
    local res = self:_ensure() and self.renderer:find(self.slot, text) or {}
    self._search_index = {}
    for page, rects in pairs(res) do
        self._search_index[tonumber(page) + 1] = to_rects(rects)
    end
    self._match_page_list = {}
    for p in pairs(self._search_index) do table.insert(self._match_page_list, p) end
    table.sort(self._match_page_list)
    local first
    for _, p in ipairs(self._match_page_list) do
        if p >= self.page_number then first = p break end
    end
    first = first or self._match_page_list[1]
    if first then
        self:setPageNumber(first)
        return true
    end
    return false
end

function WebHtmlBoxWidget:_findMatchesOnPage(page_idx)
    return self._search_index and self._search_index[page_idx] or nil
end

-- HtmlBoxWidget's version needs a MuPDF document. It is also what repaints the
-- page when DictQuickLookup steps to the next match, so without it the page
-- number changes and the screen does not.
function WebHtmlBoxWidget:_highlightSearchOnCurrentPage()
    if not self.search_term then return false end
    self.highlight_rects = self:_findMatchesOnPage(self.page_number)
    self:freeBb()
    UIManager:setDirty(self.dialog, function() return "partial", self.dimen end)
    return self.highlight_rects ~= nil
end

return WebHtmlBoxWidget
