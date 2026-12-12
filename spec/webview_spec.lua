require("spec.helper")
local json = require("mdict/json")
local WebRenderer = require("renderers/webview")

-- A scripted bridge: answers ops like the pager would, and asks for one resource during setEntry.
-- With b.lag = n, each event shows up only after n more polls (an answer that takes a while).
local function fake_bridge()
    local b = { queue = {}, provided = {}, calls = {}, polls = 0, loads = 0 }
    local function push(ev) b.queue[#b.queue + 1] = { raw = json.encode(ev), ready = b.polls + (b.lag or 0) } end
    -- (as the Android bridge's, a session passes on two results)
    function b.session(_, fn) local r1, r2 = fn(); return r1, r2 end
    function b.open(_, slot) push({ ev = "opened", slot = slot }) end
    function b.load(_, slot, base)
        b.base, b.loads = base, b.loads + 1
        push({ ev = "loaded", slot = slot, renewIn = b.renew_in })
    end
    function b.call(_, slot, id, op, args)
        b.calls[#b.calls + 1] = op
        local a = json.decode(args)
        if op == "ping" then
            push({ ev = "done", slot = slot, id = id, r = { w = 575, h = 550, dpr = 2, round = b.round,
                selectors = b.selectors } })
        elseif op == "setEntry" then
            b.entry_args = args
            push({ ev = "done", slot = slot, id = 999, r = { stale = true } })
            push({ ev = "need", slot = slot, rid = 5, path = b.entry_resource or "img/a.png" })
            b.pending = { slot = slot, id = id, html = a.html }
        elseif op == "showPage" then
            push({ ev = "done", slot = slot, id = id, r = { page = a.page } })
        elseif op == "probe" then
            push({ ev = "done", slot = slot, id = id, r = {} })
        else
            push({ ev = "done", slot = slot, id = id, r = { error = "unknown op" } })
        end
    end
    function b.provide(_, rid, path)
        b.provided[rid] = path
        local p = b.pending
        push({ ev = "done", slot = p.slot, id = p.id, r = { pages = 3, vertical = false, anchorPage = -1 } })
    end
    function b.capture(_, slot, id, ptr)
        ptr[0] = 42
        push({ ev = "captured", slot = slot, id = id, ok = true, renew = b.renew, wait = b.capture_wait })
    end
    function b.poll()
        b.polls = b.polls + 1
        local e = b.queue[1]
        if e and e.ready <= b.polls then
            table.remove(b.queue, 1)
            return e.raw
        end
    end
    function b.closeAll() end
    return b
end

describe("search probe reuse", function()
    it("keeps the index document while article documents use the other slot", function()
        local bridge = fake_bridge()
        bridge.renew_in = -1 -- the probe does not capture, even after the capture age limit
        local renderer = WebRenderer.new{ bridge = bridge, max_slots = 2 }
        local function probe()
            return renderer:probeSearch("<!doctype html>", {}, {}, function() end)
        end
        assert.truthy(probe())
        bridge.renew_in = nil
        for _, id in ipairs({ "first", "second" }) do
            assert.truthy(renderer:document({ dict_id = id, cache_root = "/c" }, 1150, 1100))
        end
        assert.truthy(probe())
        assert.equal("https://second.mdict.local/", bridge.base)
    end)

    it("reuses both hit and miss answers after another query and retries an unknown answer", function()
        local Probe = require("renderers/search_probe")
        local probe_count = 0
        local renderer = { probeSearch = function(_, _, _, books)
            probe_count = probe_count + 1
            if books[1].query == "unknown" then return {} end
            return { ["1"] = books[1].query == "hit" }
        end }
        local dict = { id = "test", search_probe_plan = { matcher = "test", asset_version = 1 } }
        local function probe(query)
            return Probe.run(renderer, {{ dict = dict, search = { query = query, kind = "monokakido" } }}).test
        end
        assert.is_false(probe("miss"))
        assert.is_true(probe("hit"))
        assert.is_false(probe("miss"))
        assert.is_true(probe("hit"))
        assert.equal(2, probe_count)
        assert.is_nil(probe("unknown"))
        assert.is_nil(probe("unknown"))
        assert.equal(4, probe_count)
    end)

    it("filters Equals misses with a revised Monokakido launcher and a known matcher", function()
        local fs = require("mdict/fs")
        local root = require("spec.helper").tmpdir("revised-search-launcher")
        local Lookup = require("mdict/lookup")
        local Probe = require("renderers/search_probe")
        local path = "monokakido-search/matcher.js"
        local builds = require("renderers/kindle-search/manifest")[path].builds
        local _, known = next(builds)
        local matcher = "/* Known matcher fixture */"
        local hash = require("mdict/zlib").crc32(0, matcher)
        assert(fs.writeAtomic(root .. "/matcher.js", matcher))
        assert(fs.writeAtomic(root .. "/launcher.js", "/* Revised launcher fixture */"))

        local function dictionary(id, launcher, matcher_file)
            return {
                id = id, title = id,
                lookup = function(_, key)
                    if key ~= ":monokakido-search" then return {} end
                    return { { key = key, record = '<div data-mk-dynamic-command></div><script src="'
                        .. launcher .. '"></script>' } }
                end,
                resource = function(_, name)
                    if name == path then return matcher_file end
                    if name == launcher then return root .. "/launcher.js" end
                end,
            }
        end
        local miss = dictionary("miss", "monokakido-search.js", root .. "/matcher.js")
        local hit = dictionary("hit", "monokakido-search/search.js", root .. "/matcher.js")
        local unknown = dictionary("unknown", "monokakido-search.js", root .. "/launcher.js")
        local renderer = { probeSearch = function(_, _, _, books)
            assert.equal(2, #books)
            assert.equal(known.name, books[1].matcher)
            assert.equal(known.name, books[2].matcher)
            return { ["1"] = false, ["2"] = true }
        end }

        local previous = builds[hash]
        builds[hash] = { name = known.name, size = #matcher }
        local ok, err = pcall(function()
            local results = Lookup.run({ miss, hit, unknown }, { "nebulon" }, {
                search = { query = "nebulon" },
                probe = function(candidates) return Probe.run(renderer, candidates) end,
            })
            local visible = {}
            for _, result in ipairs(results) do visible[#visible + 1] = result.mdict.id end
            assert.same({ "hit", "unknown" }, visible)
        end)
        builds[hash] = previous
        assert(ok, err)
    end)

    it("filters HKOUP misses with the revised launcher using the shared matcher", function()
        local fs = require("mdict/fs")
        local root = require("spec.helper").tmpdir("revised-hkoup-launcher")
        local Lookup = require("mdict/lookup")
        local Probe = require("renderers/search_probe")
        local path = "hkoup-search.js"
        local builds = require("renderers/kindle-search/manifest")[path].builds
        local revised = builds[0x287a8197]
        local source = "/* HKOUP launcher fixture */"
        local hash = require("mdict/zlib").crc32(0, source)
        local file = root .. "/" .. path
        assert(fs.writeAtomic(file, source))

        local function dictionary(id, launcher)
            return {
                id = id, title = id,
                lookup = function(_, key)
                    if key ~= ":hkoup-search" then return {} end
                    return { { key = key, record = '<section data-hkoup-search-command></section>'
                        .. '<script src="hkoup-search.js"></script>' } }
                end,
                resource = function(_, name)
                    if name == path then return launcher end
                end,
            }
        end

        local renderer = { probeSearch = function(_, html, files, books)
            assert.equal(2, #books)
            assert.equal("hkoup-probe.js", books[1].matcher)
            assert.equal(books[1].matcher, books[2].matcher)
            local _, module_count = html:gsub('data%-mdict%-module="hkoup%-probe%.js"', "")
            assert.equal(1, module_count)
            assert.truthy(fs.isFile(files[books[1].matcher]))
            return { ["1"] = false, ["2"] = true }
        end }
        local previous = builds[hash]
        -- Use the packaged build with a synthetic launcher instead of a user's MDD.
        builds[hash] = revised and { name = revised.name, size = #source, probe = revised.probe }
        local ok, err = pcall(function()
            local dicts = { dictionary("miss", file), dictionary("hit", file), dictionary("unknown") }
            local results = Lookup.run(dicts, { "nebulon" }, {
                search = { query = "nebulon" },
                probe = function(candidates) return Probe.run(renderer, candidates) end,
            })
            local visible = {}
            for _, result in ipairs(results) do visible[#visible + 1] = result.mdict.id end
            assert.same({ "hit", "unknown" }, visible)
        end)
        builds[hash] = previous
        assert(ok, err)
    end)
end)

describe("HKOUP launchers", function()
    it("keeps the document for the same launcher and reloads when the launcher changes", function()
        local bridge = fake_bridge()
        local renderer = WebRenderer.new{ bridge = bridge, max_slots = 1 }
        local doc = { dict_id = "test", cache_root = "/c", search = "hkoup", search_template = "initial" }
        assert.truthy(renderer:document(doc, 1150, 1100))
        assert.truthy(renderer:document(doc, 1150, 1100))
        assert.equal(1, bridge.loads)
        doc.search_template = "new"
        assert.truthy(renderer:document(doc, 1150, 1100))
        assert.equal(2, bridge.loads)
    end)

    it("can reload the document when a replacement article needs to initialize its controls", function()
        local bridge = fake_bridge()
        local renderer = WebRenderer.new{ bridge = bridge, max_slots = 1 }
        local doc = { dict_id = "test", cache_root = "/c", reload = true }
        local slot = assert(renderer:document(doc, 1150, 1100))
        assert.equal(slot, assert(renderer:document(doc, 1150, 1100)))
        assert.equal(2, bridge.loads)
    end)
end)

describe("search-result prefetch", function()
    it("prepares the next search result while the Kindle browser slot is available", function()
        local Manager = require("renderers/manager")
        local previous = Manager.renderer
        local count = 0
        local renderer = { bridge = { kindle = {} }, max_slots = 1, schedule = function() end }
        function renderer:startJob()
            count = count + 1
            return {}
        end
        local page = { mdict = { search = { kind = "hkoup" } } }
        local dql = { results = { {}, page }, dict_index = 1 }
        Manager.renderer = renderer
        local ok, err = pcall(function()
            Manager.prefetch({}, dql)
            assert.equal(1, count)
            assert.equal(page, dql.mdict_prefetch.r)
            local shown = { results = { page, page }, dict_index = 1, mdict_widget = {} }
            Manager.prefetch({}, shown)
            assert.equal(1, count)
        end)
        Manager.renderer = previous
        assert(ok, err)
    end)

    it("starts preparing the next Android result once navigation is underway", function()
        local Manager = require("renderers/manager")
        local prior = Manager.renderer
        local delay
        Manager.renderer = { bridge = { android = true }, max_slots = 3, schedule = function() end,
            startJob = function(_, _, _, seconds) delay = seconds; return {} end }
        local first, second = { mdict = { search = {} } }, { mdict = { search = {} } }
        local ok, err = pcall(function()
            local dql = { results = { {}, first, second }, dict_index = 1 }
            Manager.prefetch({}, dql)
            assert.equal(Manager.SEARCH_PREFETCH_DELAY, delay)
            dql.mdict_prefetch = nil
            dql.dict_index = 2
            Manager.prefetch({}, dql)
            assert.equal(second, dql.mdict_prefetch.r)
            assert.equal(0, delay)
        end)
        Manager.renderer = prior
        assert(ok, err)
    end)
end)

describe("webview renderer", function()
    it("loads a document, serves resources and renders pages", function()
        local bridge = fake_bridge()
        local wr = WebRenderer.new({ bridge = bridge,
            resolve = function(dict, path) return "/cache/" .. dict .. "/" .. path end })
        local slot = assert(wr:document({ dict_id = "dict1", cache_root = "/cache/dict1", stylesheets = {} }, 1150, 1100))
        assert.equal("https://dict1.mdict.local/", bridge.base)
        local r = assert(wr:setEntry(slot, { html = "<p>x</p>" }))
        assert.equal(3, r.pages)
        -- lists go to the pager as JSON arrays, even when empty
        assert.truthy(bridge.entry_args:find('"skipScripts":[]', 1, true))
        assert.truthy(bridge.entry_args:find('"clicks":[]', 1, true))
        assert.equal("/cache/dict1/img/a.png", bridge.provided[5])
        local buf = require("ffi").new("uint8_t[4]")
        assert.is_true(wr:renderPage(slot, 1, buf))
        assert.equal(42, buf[0])
        local _, err = wr:op(slot.id, "nope")
        assert.equal("unknown op", err)
    end)

    it("knows what an older browser cannot read, from its version or else from the pager", function()
        local wr = WebRenderer.new({ bridge = { browser_major = 75 } })
        assert.is_false(wr.has_round)
        assert.is_false(wr.has_selectors)
        wr = WebRenderer.new({ bridge = { browser_major = 109 } })
        assert.is_false(wr.has_round)
        assert.is_true(wr.has_selectors)
        local bridge = fake_bridge()
        bridge.round, bridge.selectors = false, true
        wr = WebRenderer.new({ bridge = bridge })
        assert.is_nil(wr.has_round)
        assert.is_nil(wr.has_selectors)
        assert(wr:document({ dict_id = "dict1", cache_root = "/cache/dict1", stylesheets = {} }, 1150, 1100))
        assert.is_false(wr.has_round)
        assert.is_true(wr.has_selectors)
    end)

    it("fails a lost WebView's operation and opens a fresh slot on the next lookup", function()
        local bridge = fake_bridge()
        bridge.op_timeout = 0.01
        local wr = WebRenderer.new({ bridge = bridge, max_slots = 1 })
        local doc = { dict_id = "a", cache_root = "/c" }
        local slot = assert(wr:document(doc, 1150, 1100))
        local call = bridge.call
        bridge.call = function(_, id)
            bridge.queue[#bridge.queue + 1] = { ready = 0, raw = json.encode({
                ev = "slot_lost", slot = id, msg = "Android WebView renderer crashed",
            }) }
        end
        local result, err = wr:setEntry(slot, { html = "<p>genuine</p>" })
        assert.is_nil(result)
        assert.equal("Android WebView renderer crashed", err)
        assert.is_nil(slot.key)
        bridge.call = call
        local fresh = assert(wr:document(doc, 1150, 1100))
        assert.are_not.equal(slot, fresh)
        assert.truthy(wr:setEntry(fresh, { html = "<p>other</p>" }))
    end)

    it("releases a timed-out Android entry's slot before another lookup", function()
        local bridge = fake_bridge()
        bridge.android, bridge.op_timeout = true, 0.01
        local closed
        function bridge:close(id) closed = id end
        local wr = WebRenderer.new({ bridge = bridge, max_slots = 1 })
        local doc = { dict_id = "a", cache_root = "/c" }
        local slot = assert(wr:document(doc, 1150, 1100))
        local call = bridge.call
        bridge.call = function() end
        local result, err = wr:setEntry(slot, { html = "<p>genuine</p>" })
        assert.is_nil(result)
        assert.equal("timeout", err)
        assert.equal(slot.id, closed)
        assert.is_nil(slot.key)
        bridge.call = call
        assert.are_not.equal(slot, assert(wr:document(doc, 1150, 1100)))
    end)

    it("reuses a loaded document for the same dictionary", function()
        local bridge = fake_bridge()
        local wr = WebRenderer.new({ bridge = bridge })
        local a = assert(wr:document({ dict_id = "a", cache_root = "/c", stylesheets = { "s.css" } }, 1150, 1100))
        local loads = 0
        local load = bridge.load
        bridge.load = function(...) loads = loads + 1; return load(...) end
        local b = assert(wr:document({ dict_id = "a", cache_root = "/c", stylesheets = { "s.css" } }, 1150, 1100))
        assert.equal(a, b)
        assert.equal(0, loads)
        local c = assert(wr:document({ dict_id = "b", cache_root = "/c", stylesheets = {} }, 1150, 1100))
        assert.are_not.equal(a.id, c.id)
        assert.equal(1, loads)
        assert(wr:document({ dict_id = "c", cache_root = "/c", stylesheets = {} }, 1150, 1100))
        assert.equal(2, loads)
        -- a fourth dictionary evicts the least recently used slot
        local d = assert(wr:document({ dict_id = "d", cache_root = "/c", stylesheets = {} }, 1150, 1100))
        assert.equal(3, loads)
        assert.equal(3, #wr.slots)
        assert.equal(a.id, d.id)
        -- unless told to leave it alone
        local e = assert(wr:document({ dict_id = "e", cache_root = "/c", stylesheets = {} }, 1150, 1100,
            { [c.id] = true }))
        assert.are_not.equal(c.id, e.id)
        assert.equal(4, loads)
        -- a WebView that captured slowly asks for its document again (to load it into a new one)
        bridge.renew = true
        assert.is_true(wr:renderPage(e, 0, require("ffi").new("uint8_t[4]")))
        bridge.renew = nil
        assert.equal(e, assert(wr:document({ dict_id = "e", cache_root = "/c", stylesheets = {} }, 1150, 1100)))
        assert.equal(5, loads)
        assert(wr:document({ dict_id = "e", cache_root = "/c", stylesheets = {} }, 1150, 1100))
        assert.equal(5, loads)
    end)

    it("renews an old WebView that keeps its document", function()
        local bridge = fake_bridge()
        local wr = WebRenderer.new({ bridge = bridge })
        local doc = { dict_id = "a", cache_root = "/c", stylesheets = {} }
        bridge.renew_in = 60000
        local a = assert(wr:document(doc, 1150, 1100))
        local loads = 0
        local load = bridge.load
        bridge.load = function(...) loads = loads + 1; return load(...) end
        assert.equal(a, assert(wr:document(doc, 1150, 1100)))
        assert.equal(0, loads)
        a.renew_at = a.renew_at - 61 -- a minute later
        assert.equal(a, assert(wr:document(doc, 1150, 1100)))
        assert.equal(1, loads)
        assert.is_true(a.renew_at > require("mdict/clock")() + 59)
        assert(wr:document(doc, 1150, 1100))
        assert.equal(1, loads)
    end)

    -- a scheduler run by hand: run() does one round of the scheduled functions
    local function scheduler()
        local sch = { tasks = {} }
        sch.schedule = function(_, fn) sch.tasks[#sch.tasks + 1] = fn end
        sch.unschedule = function(fn)
            for i = #sch.tasks, 1, -1 do if sch.tasks[i] == fn then table.remove(sch.tasks, i) end end
        end
        sch.run = function()
            local t = sch.tasks
            sch.tasks = {}
            for _, fn in ipairs(t) do fn() end
            return #t
        end
        return sch
    end

    local function renderer(bridge, sch)
        return WebRenderer.new({ bridge = bridge, schedule = sch.schedule, unschedule = sch.unschedule,
            resolve = function(dict, path) return "/cache/" .. dict .. "/" .. path end })
    end

    local doc_a = { dict_id = "a", cache_root = "/c", stylesheets = {} }
    local doc_b = { dict_id = "b", cache_root = "/c", stylesheets = {} }

    it("keeps a preloaded launcher when only the page icon was missing", function()
        local bridge, sch = fake_bridge(), scheduler()
        bridge.preview_pause, bridge.entry_resource = true, "favicon.ico"
        local wr = renderer(bridge, sch)
        local preview_id = wr.max_slots + 1
        local job = assert(wr:preloadPreview(doc_a, "<div>launcher</div>", function() return true end))
        wr:finishJob(job)
        assert.is_true(job.result)
        assert.equal("", bridge.provided[5])

        local next_job = wr:startJob(function()
            local slot = assert(wr:document(doc_a, 1150, 1100, nil, true))
            assert.equal(preview_id, slot.id)
            assert.equal(1, bridge.loads)
        end)
        wr:finishJob(next_job)
        assert(next_job.ok, next_job.err)
    end)

    it("abandons idle preview preloads when cache assets are missing", function()
        local bridge, sch = fake_bridge(), scheduler()
        bridge.preview_pause = true
        local closed
        function bridge:close(id) closed = id end
        local wr = renderer(bridge, sch)
        local job = assert(wr:preloadPreview(doc_a, "<div>launcher</div>", function() return true end))
        wr:finishJob(job)
        assert(job.ok, job.err)
        assert.is_false(job.result)
        assert.equal("", bridge.provided[5])
        assert.equal(wr.max_slots + 1, closed)

        local foreground = assert(wr:document(doc_a, 1150, 1100))
        assert(wr:setEntry(foreground, { html = "<p>article</p>" }))
        assert.equal("/cache/a/img/a.png", bridge.provided[5])
    end)

    it("pauses a retained tab preview and resumes it before reuse", function()
        local bridge, sch = fake_bridge(), scheduler()
        local transitions = {}
        function bridge:setPreviewPaused(id, paused)
            transitions[#transitions + 1] = { id, paused }
        end
        local wr = renderer(bridge, sch)
        local preview_id = wr.max_slots + 1
        local function prepare(on_acquire)
            local job = wr:startJob(function()
                assert(wr:document(doc_a, 1150, 1100, nil, true))
                on_acquire()
                return true
            end)
            wr:finishJob(job)
            assert(job.ok, job.err)
        end

        prepare(function() assert.same({}, transitions) end)
        assert(wr:document(doc_a, 1150, 1100))
        assert.same({ { preview_id, true } }, transitions)

        prepare(function()
            assert.same({ { preview_id, true }, { preview_id, false } }, transitions)
        end)
        assert.same({ { preview_id, true }, { preview_id, false }, { preview_id, true } }, transitions)
    end)

    it("keeps a paused preview for ten minutes while preserving its remaining active age", function()
        local bridge, sch = fake_bridge(), scheduler()
        bridge.preview_pauses_renewal, bridge.renew_in = true, 10000
        local delays, closed = {}, nil
        local schedule = sch.schedule
        sch.schedule = function(delay, fn)
            delays[fn] = delay
            schedule(delay, fn)
        end
        function bridge:setPreviewPaused() end
        function bridge:close(id) closed = id end
        local wr = renderer(bridge, sch)
        local preview, active_deadline
        local first = wr:startJob(function()
            preview = assert(wr:document(doc_a, 1150, 1100, nil, true))
            active_deadline = preview.renew_at
            return true
        end)
        wr:finishJob(first)
        assert(first.ok, first.err)
        assert.equal(600, delays[preview.preview_expiry])
        assert.is_nil(preview.renew_at)
        wr:cancelPreviewPreload()
        assert.equal(preview, wr.slots[preview.id])

        local reopened = wr:startJob(function()
            assert.equal(preview, assert(wr:document(doc_a, 1150, 1100, nil, true)))
            assert.equal(1, bridge.loads)
            assert.is_true(preview.renew_at >= active_deadline)
            return true
        end)
        wr:finishJob(reopened)
        assert(reopened.ok, reopened.err)
        sch.run()
        assert.equal(preview.id, closed)
        assert.is_nil(wr.slots[preview.id])
    end)

    it("retires the preview WebView after a slow capture", function()
        local bridge, sch = fake_bridge(), scheduler()
        local closed
        bridge.capture_wait = 350
        function bridge:close(id) closed = id end
        local wr = renderer(bridge, sch)
        local preview_id = wr.max_slots + 1
        local job = wr:startJob(function()
            local preview = assert(wr:document(doc_a, 1150, 1100, nil, true))
            assert.is_true(wr:renderPage(preview, 0, require("ffi").new("uint8_t[4]")))
            return true
        end)
        wr:finishJob(job)
        assert(job.ok, job.err)
        assert.equal(preview_id, closed)
        assert.is_nil(wr.slots[preview_id])
    end)

    it("runs background jobs a step at a time while other work goes on", function()
        local bridge, sch = fake_bridge(), scheduler()
        bridge.lag = 3
        local wr = renderer(bridge, sch)
        local shown = assert(wr:document(doc_a, 1150, 1100))
        local done
        local job = wr:startJob(function()
            local slot = assert(wr:document(doc_b, 1150, 1100, { [shown.id] = true }))
            local r = assert(wr:setEntry(slot, { html = "<p>b</p>" }))
            return { slot = slot, pages = r.pages }
        end, function(j) done = j end)
        assert.is_nil(done)
        -- the job yields while it waits; a blocking op on the shown slot still works in between
        sch.run()
        sch.run()
        assert.is_nil(done)
        local r = assert(wr:op(shown.id, "showPage", { page = 0 }))
        assert.equal(0, r.page)
        local rounds = 0
        while not done and rounds < 200 do
            sch.run()
            rounds = rounds + 1
        end
        assert.is_true(rounds > 2)
        assert.is_true(done.ok)
        assert.equal(job, done)
        assert.are_not.equal(shown.id, done.result.slot.id)
        assert.equal(3, done.result.pages)
        assert.equal("/cache/b/img/a.png", bridge.provided[5])
        assert.is_nil(done.result.slot.job)
        assert.equal(0, #sch.tasks)
    end)

    it("finishes a job at once when its result is wanted, and stops a cancelled one", function()
        local bridge, sch = fake_bridge(), scheduler()
        bridge.lag = 2
        local wr = renderer(bridge, sch)
        local job = wr:startJob(function()
            local slot = assert(wr:document(doc_b, 1150, 1100))
            return assert(wr:setEntry(slot, { html = "<p>b</p>" })).pages
        end)
        sch.run()
        assert.is_falsy(job.done)
        wr:finishJob(job)
        assert.is_true(job.done)
        assert.equal(3, job.result)
        assert.equal(0, #sch.tasks)

        local ended
        local cancelled = wr:startJob(function()
            local slot = assert(wr:document(doc_a, 1150, 1100))
            return wr:setEntry(slot, { html = "<p>a</p>" })
        end, function(j) ended = j end)
        sch.run()
        wr:cancelJob(cancelled)
        for _ = 1, 50 do if ended then break end sch.run() end
        assert.is_false(ended.ok)
        assert.equal(WebRenderer.CANCELLED, ended.err)
        -- nothing it asked for is left pending
        assert.equal(0, #bridge.queue)
    end)

    it("keeps a slot a job uses for that job", function()
        local bridge, sch = fake_bridge(), scheduler()
        bridge.lag = 2
        local wr = renderer(bridge, sch)
        local held
        local job = wr:startJob(function()
            held = assert(wr:document(doc_b, 1150, 1100))
            return wr:setEntry(held, { html = "<p>b</p>" })
        end)
        while not held do sch.run() end
        assert.is_falsy(job.done)
        assert.equal(job, held.job)
        -- the same document, wanted meanwhile, goes into another slot
        local other = assert(wr:document(doc_b, 1150, 1100))
        assert.are_not.equal(held.id, other.id)
        wr:finishJob(job)
        assert.is_nil(held.job)
    end)

    it("times out when the backend never answers", function()
        local bridge = fake_bridge()
        bridge.call = function() end
        local wr = WebRenderer.new({ bridge = bridge })
        local _, err = wr:op(1, "ping", {}, 0.05)
        assert.equal("timeout", err)
    end)

    it("gives a tap the link it is on, else the nearest one within reach", function()
        local icon = { x0 = 940, y0 = 200, x1 = 958, y1 = 236, uri = "mdict-sound://a.aac" }
        local word = { x0 = 700, y0 = 200, x1 = 740, y1 = 260, uri = "bword://x" }
        local links = { word, icon }
        assert.equal(icon, (WebRenderer.linkAt(links, 950, 210, 30)))
        -- a few pixels past the icon's right edge: still the icon, with how far
        local l, d = WebRenderer.linkAt(links, 964, 216, 30)
        assert.equal(icon, l)
        assert.is_true(d > 5 and d < 7)
        -- too far, or no reach: nothing
        assert.is_nil(WebRenderer.linkAt(links, 1000, 216, 30))
        assert.is_nil(WebRenderer.linkAt(links, 964, 216, 0))
        -- between two links, the nearer one
        assert.equal(word, (WebRenderer.linkAt({ icon, word }, 745, 230, 30)))
        assert.is_nil(WebRenderer.linkAt(nil, 1, 1, 30))
    end)

    it("wakes its caller once, outside the bridge's session, while waiting", function()
        local bridge = fake_bridge()
        bridge.lag = 3
        local in_session = false
        bridge.session = function(_, fn)
            in_session = true
            local a, b = fn()
            in_session = false
            return a, b
        end
        local due, woke = 0, {}
        local wr = WebRenderer.new({ bridge = bridge,
            wake_at = function() return due end,
            on_wake = function() woke[#woke + 1] = in_session; due = nil end })
        local r = assert(wr:op(1, "ping", {}, 1))
        assert.equal(575, r.w)
        assert.same({ false }, woke)
        -- without on_wake, wake_at is not asked
        local plain = WebRenderer.new({ bridge = fake_bridge(), wake_at = function() error("asked") end })
        assert.truthy(plain:op(1, "ping", {}, 1))
    end)

    it("does not count the time spent extracting resources toward the timeout", function()
        local bridge = fake_bridge()
        local now = require("mdict/clock")
        -- each extraction takes 30 ms, and the op asks for five before it is done
        local wr = WebRenderer.new({ bridge = bridge, resolve = function(_, path)
            local t = now() + 0.03
            while now() < t do end
            return "/c/" .. path
        end })
        bridge.call = function(_, slot, id)
            for rid = 1, 5 do
                bridge.queue[#bridge.queue + 1] = { raw = json.encode({ ev = "need", slot = slot, rid = rid,
                    path = "f" .. rid .. ".otf" }), ready = 0 }
            end
            bridge.queue[#bridge.queue + 1] = { raw = json.encode({ ev = "done", slot = slot, id = id, r = {} }),
                ready = 0 }
        end
        bridge.provide = function(_, rid, path) bridge.provided[rid] = path end
        wr.slots[1] = { id = 1, dict_id = "d" }
        local r, err = wr:op(1, "setEntry", {}, 0.1)
        assert.is_nil(err)
        assert.truthy(r)
        assert.equal("/c/f5.otf", bridge.provided[5])
        assert.is_true(wr.serving >= 0.15)
    end)
end)
