local helper = require("spec.helper")

-- G_reader_settings stub
local store = {}
_G.G_reader_settings = {
    readSetting = function(_, k) return store[k] end,
    saveSetting = function(_, k, v) store[k] = v end,
}

local Integration = require("mdict/integration")
local Library = require("mdict/library")
local ReaderDictionary = require("apps/reader/modules/readerdictionary")
local DictQuickLookup = require("ui/widget/dictquicklookup")

describe("integration", function()
    local lib, rd
    setup(function()
        ReaderDictionary.reset()
        ReaderDictionary.stardict = { { name = "Star", file = "/dict/star.ifo" } }
        ReaderDictionary.sdcv_db = { Star = { apples = "star apples", bank = "star bank" } }
        rd = ReaderDictionary:new({ ui = {} })
        local fx = helper.fixtures()
        lib = Library.new({ dirs = { fx }, cache_dir = helper.tmpdir("integ") })
        lib:scan(Integration.stardictNames(ReaderDictionary))
        Integration.install({ library = lib })
        assert.is_true(Integration.syncIfos(ReaderDictionary, rd))
    end)

    it("adds MDict dictionaries to KOReader's list", function()
        local names = {}
        for _, n in ipairs(rd.enabled_dict_names) do names[n] = true end
        assert.is_true(names["Star"])
        assert.is_true(names["Basic Test"])
        assert.is_true(names["Multi"])
        -- syncing again does not duplicate them
        local n = #rd.enabled_dict_names
        Integration.syncIfos(ReaderDictionary, rd)
        assert.equal(n, #rd.enabled_dict_names)
    end)

    it("merges results in dictionary order and skips sdcv when not needed", function()
        local results = rd:startSdcv("apples", rd.enabled_dict_names, false)
        assert.equal("Basic Test", results[1].dict)
        assert.equal("Apple", results[1].word)
        assert.is_true(results[1].is_html)
        local found_star = false
        for _, r in ipairs(results) do if r.dict == "Star" then found_star = true end end
        assert.is_true(found_star)
        -- sdcv did not receive MDict names
        for _, name in ipairs(rd.last_sdcv_names) do assert.is_nil(lib:byTitle(name)) end
        local calls = rd.sdcv_calls
        results = rd:startSdcv("Bank", { "Multi" }, false)
        assert.equal(calls, rd.sdcv_calls)
        assert.equal(3, #results)
        -- nothing anywhere: KOReader's placeholder stays
        results = rd:startSdcv("zzzzqqq", rd.enabled_dict_names, false)
        assert.is_true(results[1].no_result)
    end)

    it("looks up the longest Japanese prefix that is a headword", function()
        local results = rd:startSdcv("日本語の辞書", { "Basic Test" }, false)
        assert.equal("日本語", results[1].word)
        assert.is_true(results[1].is_html)
        results = rd:startSdcv("本語", { "Basic Test" }, false)
        assert.is_true(results[1].no_result)
    end)

    it("opens HKOUP search for a typed key miss ahead of an MDX prefix match", function()
        Integration.state.searchAvailable = function() return true end
        rd:onShowDictionaryLookup()
        local dialog = rd.dictionary_lookup_dialog
        dialog.input = "the capital"
        dialog.buttons[1][1].callback()
        Integration.state.searchAvailable = nil
        local result
        for _, r in ipairs(rd.shown.results) do if r.dict == "HKOUP Search" then result = r end end
        assert.truthy(result)
        assert.equal("the capital", result.word)
        assert.equal("the capital", result.mdict.search.query)
        assert.truthy(result.mdict.html:find("data-hkoup-search-command", 1, true))
        assert.is_nil(result.mdict.article_link)
        local regular = rd:startSdcv("the capital", { "HKOUP Search" }, true)
        assert.equal("the capitalism", regular[1].word)
        assert.is_nil(regular[1].mdict.search)
        rd:onHtmlDictionaryLinkTapped("HKOUP Search", { uri = "entry://the%20capitalism" })
        local linked = rd.shown.results[1].mdict
        assert.equal("the capitalism", linked.key)
        assert.is_true(linked.article_link)
    end)

    it("passes a typed Monokakido pattern verbatim and opens keyed search launchers", function()
        Integration.state.searchAvailable = function() return true end
        rd:onShowDictionaryLookup()
        local dialog = rd.dictionary_lookup_dialog
        dialog.input = "p?ach"
        dialog.buttons[1][1].callback()
        Integration.state.searchAvailable = nil
        local result
        for _, r in ipairs(rd.shown.results) do if r.dict == "Monokakido Search" then result = r end end
        assert.truthy(result)
        assert.equal("p?ach", result.mdict.search.query)
        local regular = rd:startSdcv("peach", { "Monokakido Search" }, false)
        assert.equal("monokakido", regular[1].mdict.search.kind)
    end)

    it("routes typed exact hits directly to a search page in each supported dictionary", function()
        local hkoup, mono = lib:byTitle("HKOUP Search"), lib:byTitle("Monokakido Search")
        local checked, originals = {}, {}
        for _, d in ipairs({ hkoup, mono }) do
            d.search_command = nil
            originals[d] = d.lookup
            d.lookup = function(self, word, opts)
                checked[#checked + 1] = word
                return originals[self](self, word, opts)
            end
        end
        Integration.state.searchAvailable = function() return true end
        local ok, err = pcall(function()
            for _, word in ipairs({ "the capitalism", "cheap", "apples" }) do
                rd:onShowDictionaryLookup()
                local dialog = rd.dictionary_lookup_dialog
                dialog.input = word
                dialog.buttons[1][1].callback()
                local pages, ordinary = {}, {}
                for _, r in ipairs(rd.shown.results) do
                    if r.dict == hkoup.title or r.dict == mono.title then
                        assert.is_nil(pages[r.dict])
                        assert.truthy(r.mdict.search)
                        assert.equal(word, r.mdict.search.query)
                        pages[r.dict] = true
                    else
                        ordinary[r.dict] = r
                    end
                end
                assert.same({ [hkoup.title] = true, [mono.title] = true }, pages)
                if word == "apples" then
                    assert.equal("Apple", ordinary["Basic Test"].word)
                    assert.equal("star apples", ordinary.Star.definition)
                end
            end
            assert.is_true(rd:onLookupWord("cheap"))
            for _, r in ipairs(rd.shown.results) do
                if r.dict == mono.title then assert.equal("cheap", r.mdict.search.query) end
            end
            assert.truthy(#checked > 0)
            for _, word in ipairs(checked) do
                assert.truthy(word == ":hkoup-search" or word == ":monokakido-search", word)
            end
            rd:onHtmlDictionaryLinkTapped(mono.title, { uri = "entry://cheap" })
            assert.equal(1, #rd.shown.results)
            assert.equal("cheap", rd.shown.results[1].mdict.key)
            assert.is_nil(rd.shown.results[1].mdict.search)
        end)
        for d, lookup in pairs(originals) do d.lookup = lookup end
        Integration.state.searchAvailable = nil
        assert(ok, err)
    end)

    it("opens a linked article when the same key has a search launcher", function()
        local mono = lib:byTitle("Monokakido Search")
        rd:onHtmlDictionaryLinkTapped(mono.title, { uri = "entry://particularize" })
        assert.equal(1, #rd.shown.results)
        local result = rd.shown.results[1]
        assert.equal("particularize", result.mdict.key)
        assert.is_nil(result.mdict.search)
        assert.truthy(result.mdict.html:find("An example.", 1, true))
    end)

    it("opens the article at its anchor when a search launcher shares the key", function()
        local mono = lib:byTitle("Monokakido Search")
        rd:onHtmlDictionaryLinkTapped(mono.title, { uri = "bword://%70articularize#example-1" })
        assert.equal(1, #rd.shown.results)
        local result = rd.shown.results[1]
        assert.equal("example-1", result.mdict.anchor)
        assert.truthy(result.mdict.html:find('id="example-1"', 1, true))
    end)

    it("enlarges a linked article without looking up the article key as text", function()
        rd:onHtmlDictionaryLinkTapped("Monokakido Search", { uri = "entry://particularize#example-1" })
        local results, word = rd.shown.results, rd.shown.word
        local previous_show = rd.showDict
        local previous_lookup = rd.startSdcv
        local lookups, expanded, resumed = 0
        local ok, err = pcall(function()
            Integration.state.searchAvailable = function() return true end
            Integration.state.widget = function(popup, result)
                if popup.temp_large_window then resumed = popup.mdict_resize_entry end
                return { htmlbox_widget = { entry = { topic_scroll = 250 } }, free = function() end, result = result }
            end
            local popup = DictQuickLookup:new{ word = word, results = results, ui = { dictionary = rd } }
            rd.showDict = function(self, shown_word, shown_results, ...)
                previous_show(self, shown_word, shown_results, ...)
                expanded = DictQuickLookup:new{ word = shown_word, results = shown_results, ui = popup.ui }
            end
            rd.startSdcv = function(self, ...)
                lookups = lookups + 1
                return previous_lookup(self, ...)
            end
            assert.is_true(popup:setTemporaryLargeWindowMode())
            assert.equal(0, lookups)
            assert.is_true(expanded.temp_large_window)
            assert.equal(results, expanded.results)
            assert.equal("example-1", expanded.results[1].mdict.anchor)
            assert.equal(results[1], resumed.result)
            assert.equal(250, resumed.entry.topic_scroll)
            rd:onLookupWord(word)
            assert.equal(1, lookups)
        end)
        rd.showDict, rd.startSdcv = nil, nil
        DictQuickLookup.temp_large_window_request = nil
        Integration.state.searchAvailable, Integration.state.widget = nil, nil
        assert(ok, err)
    end)

    it("keeps the query footer for lookups and skips it for linked articles", function()
        local mono = lib:byTitle("Monokakido Search")
        rd:onHtmlDictionaryLinkTapped(mono.title, { uri = "entry://cheap" })
        local linked = rd.shown.results[1]
        local direct = rd:startSdcv("cheap", { mono.title }, false)[1]
        local function with_footer(result)
            local popup = DictQuickLookup:new({ results = { result }, word = "cheap",
                definition = result.definition, is_html = true })
            popup:addQueryWordToResult()
            return popup.definition
        end
        assert.equal(linked.definition, with_footer(linked))
        assert.equal(direct.definition .. "<br/>_______<br/>(query : cheap)", with_footer(direct))
    end)

    it("keeps the launcher for native lookup and links that target only a launcher", function()
        local mono = lib:byTitle("Monokakido Search")
        local enabled = rd.enabled_dict_names
        rd.enabled_dict_names = { mono.title }
        Integration.state.searchAvailable = function() return true end
        rd:onShowDictionaryLookup()
        local dialog = rd.dictionary_lookup_dialog
        dialog.input = "particularize"
        dialog.buttons[1][1].callback()
        rd.enabled_dict_names = enabled
        Integration.state.searchAvailable = nil
        assert.equal(1, #rd.shown.results)
        assert.equal("particularize", rd.shown.results[1].mdict.search.query)
        rd:onHtmlDictionaryLinkTapped(mono.title, { uri = "entry://peach" })
        assert.equal("monokakido", rd.shown.results[1].mdict.search.kind)
    end)

    it("keeps native, keyed and unconfirmed results when one search index is empty", function()
        local hkoup, mono = lib:byTitle("HKOUP Search"), lib:byTitle("Monokakido Search")
        Integration.state.searchAvailable = function() return true end
        Integration.state.searchProbe = function(launchers)
            local checks = {}
            for _, launcher in ipairs(launchers) do checks[launcher.dict.id] = launcher.search end
            assert.equal(2, #launchers)
            assert.equal("apples", checks[hkoup.id].query)
            assert.same({ mode = "equals", exactCase = false }, checks[mono.id].view)
            assert.is_true(checks[mono.id].native)
            assert.is_true(checks[hkoup.id].native)
            return { [hkoup.id] = false }
        end
        local ok, err = pcall(function()
            rd:onShowDictionaryLookup()
            local dialog = rd.dictionary_lookup_dialog
            dialog.input = "apples"
            dialog.buttons[1][1].callback()
        end)
        Integration.state.searchProbe, Integration.state.searchAvailable = nil, nil
        assert(ok, err)
        local found = {}
        for _, r in ipairs(rd.shown.results) do found[r.dict] = r end
        assert.is_nil(found[hkoup.title])
        assert.equal("apples", found[mono.title].mdict.search.query)
        assert.equal("Apple", found["Basic Test"].word)
        assert.equal("star apples", found.Star.definition)
    end)

    it("merges StarDict results after starting the Android Equals probe", function()
        local hkoup, mono = lib:byTitle("HKOUP Search"), lib:byTitle("Monokakido Search")
        local names = { mono.title, "Star", hkoup.title }
        local calls = rd.sdcv_calls or 0
        Integration.state.parallelSearch = true
        Integration.state.searchProbe = function(launchers, _, lookup_other)
            assert.equal(2, #launchers)
            assert.equal(calls, rd.sdcv_calls or 0)
            assert.equal("function", type(lookup_other))
            lookup_other()
            assert.equal(calls + 1, rd.sdcv_calls)
            return { [hkoup.id] = false, [mono.id] = true }
        end
        local co = coroutine.create(function()
            Integration.input_search[rd] = { query = "apples" }
            return rd:startSdcv("apples", names, false)
        end)
        local ok, results = coroutine.resume(co)
        Integration.input_search[rd], Integration.state.parallelSearch, Integration.state.searchProbe = nil, nil, nil
        assert.is_true(ok, results)
        assert.equal(2, #results)
        assert.equal(mono.title, results[1].dict)
        assert.equal("Star", results[2].dict)
    end)

    it("uses ordinary CJK prefix fallback after the only search launcher is empty", function()
        local hkoup = lib:byTitle("HKOUP Search")
        local lookup = hkoup.lookup
        local prefix_calls = 0
        hkoup.lookup = function(self, word, opts)
            if word == "日本語" then prefix_calls = prefix_calls + 1 end
            return lookup(self, word, opts)
        end
        Integration.state.searchProbe = function() return { [hkoup.id] = false } end
        Integration.input_search[rd] = { query = "日本語の辞書" }
        local ok, results = pcall(rd.startSdcv, rd, "日本語の辞書", { hkoup.title, "Basic Test" }, false)
        Integration.input_search[rd], Integration.state.searchProbe, hkoup.lookup = nil, nil, lookup
        assert(ok, results)
        assert.equal(0, prefix_calls)
        assert.equal(1, #results)
        assert.equal("日本語", results[1].word)
    end)

    it("shows KOReader's lookup message once it is due, while MDict looks words up", function()
        local repaints = 0
        package.loaded["ui/uimanager"] = { unschedule = function() end,
            forceRePaint = function() repaints = repaints + 1 end }
        local msg = { invisible = true, _delayed_show_action = function() end }
        function msg:onShow() self.shown = true end
        rd.lookup_progress_msg, rd.lookup_msg_delay = msg, 0
        local ticks = 0
        local show = Integration.showLookupMessage
        Integration.showLookupMessage = function() ticks = ticks + 1; return show() end
        rd:startSdcv("apples", { "Basic Test", "Multi" }, false)
        Integration.showLookupMessage = show
        -- after the first dictionary (with no delay it is due at once), and only once
        assert.is_true(ticks >= 1)
        assert.is_true(msg.shown)
        assert.is_false(msg.invisible)
        assert.equal(1, repaints)
        assert.is_nil(Integration.lookupMessageDue())
        -- not due yet: it stays pending, and nothing is shown
        local later = { invisible = true }
        function later:onShow() self.shown = true end
        rd.lookup_progress_msg, rd.lookup_msg_delay = later, 60
        rd:startSdcv("apples", { "Basic Test" }, false)
        assert.is_nil(later.shown)
        assert.truthy(Integration.lookupMessageDue())
        -- the popup taking over clears it
        rd:stardictLookup("apples", { "Basic Test" }, false)
        assert.is_nil(Integration.lookupMessageDue())
        rd.lookup_progress_msg, rd.lookup_msg_delay = nil, nil
        package.loaded["ui/uimanager"] = nil
    end)

    it("adds a note for dictionaries that cannot answer yet", function()
        local d = lib:byTitle("Multi")
        local orig = d.lookup
        d.lookup = function() return nil, "indexing" end
        local ok, results = pcall(rd.startSdcv, rd, "Bank", { "Multi" }, false)
        d.lookup = orig
        assert.is_true(ok, tostring(results))
        assert.equal(1, #results)
        assert.is_true(results[1].mdict_note)
        assert.truthy(results[1].definition:find("being indexed", 1, true))
    end)

    it("replaces placeholders and keeps MDict fields through showDict", function()
        rd:stardictLookup("lookup", { "Basic Test" }, false)
        assert.equal(2, #rd.shown.results)
        rd:stardictLookup("apples", { "Basic Test" }, false)
        local r = rd.shown.results
        assert.equal(1, #r)
        assert.is_true(r[1].is_html)
        assert.equal(lib:byTitle("Basic Test").res_dir, r[1].dictionary_resource_directory)
        -- readied for MuPDF only when shown, one result at a time
        assert.is_nil(r[1].mdict_static)
        local dql = DictQuickLookup:new({ results = r })
        assert.equal("html", dql.text_widget.kind)
        -- MuPDF needs the resources up front when no other renderer is active
        assert.truthy(require("mdict/fs").isFile(lib:byTitle("Basic Test").res_dir .. "/basic.css"))
        -- and the entry's stylesheet in its CSS: MuPDF does not read the <link> in the entry
        assert.truthy(dql.css:find(".hw{font-weight:bold}", 1, true))
        assert.truthy(r[1].css:find(".hw{font-weight:bold}", 1, true))
    end)

    it("handles MDict link schemes", function()
        local played
        Integration.state.playSound = function(dict, path, sources) played = { dict, path, sources } end
        rd.shown = nil
        rd:onHtmlDictionaryLinkTapped("Basic Test", { uri = "sound://audio/x.mp3" })
        assert.same({ "Basic Test", "audio/x.mp3" }, played)
        assert.is_nil(rd.shown)
        played = nil
        rd:onHtmlDictionaryLinkTapped("Basic Test", { uri = "mdict-sound://audio/y.mp3" })
        assert.same({ "Basic Test", "audio/y.mp3" }, played)
        assert.is_nil(rd.shown)
        -- an audio player's sources (see WebHtmlBoxWidget:_tapEntry)
        rd:onHtmlDictionaryLinkTapped("Basic Test",
            { uri = "mdict-sound://a.mp3", sources = { "a.mp3", "https://example.org/a.mp3" } })
        assert.same({ "Basic Test", "a.mp3", { "a.mp3", "https://example.org/a.mp3" } }, played)
        rd:onHtmlDictionaryLinkTapped("Basic Test", { uri = "#sense2" })
        assert.is_nil(rd.shown)
        rd:onHtmlDictionaryLinkTapped("Basic Test", { uri = "bword://apples", text = "apples!" })
        assert.equal("Apple", rd.shown.results[1].word)
        -- targets are URL-encoded in some dictionaries
        rd.shown = nil
        local link = { uri = "bword://%61pples", text = "apples" }
        rd:onHtmlDictionaryLinkTapped("Basic Test", link)
        assert.equal("Apple", rd.shown.results[1].word)
        assert.equal("bword://%61pples", link.uri)
        Integration.state.playSound = nil
    end)

    it("lets the renderer provide the definition widget", function()
        local made = 0
        Integration.state.widget = function(_, r)
            made = made + 1
            return { kind = "web", html = r.mdict.html, free = function() end }
        end
        local results = rd:startSdcv("apples", rd.enabled_dict_names, false)
        local dql = DictQuickLookup:new({ results = results })
        assert.equal("web", dql.text_widget.kind)
        -- switch to the StarDict result and back
        local star
        for i, r in ipairs(results) do if r.dict == "Star" then star = i end end
        dql:changeDictionary(star)
        assert.equal("text", dql.text_widget.kind)
        dql:changeDictionary(1)
        assert.equal("web", dql.text_widget.kind)
        assert.equal(2, made)
        Integration.state.widget = nil
    end)

    it("stops a result's sound when the popup leaves the result or closes", function()
        local stops = 0
        Integration.state.stopSound = function() stops = stops + 1 end
        local results = rd:startSdcv("apples", rd.enabled_dict_names, false)
        local dql = DictQuickLookup:new({ results = results })
        local opened = stops
        dql:changeDictionary(2)
        assert.equal(opened + 1, stops)
        dql:onCloseWidget()
        assert.equal(opened + 2, stops)
        Integration.state.stopSound = nil
    end)

    it("gives MuPDF the dictionary's CSS for a result the renderer cannot show", function()
        Integration.state.renderer = function() return {} end
        Integration.state.widget = function() return nil end
        rd:stardictLookup("apples", { "Basic Test" }, false)
        local r = rd.shown.results[1]
        assert.is_nil(r.css)
        local dql = DictQuickLookup:new({ results = rd.shown.results })
        assert.equal("html", dql.text_widget.kind)
        assert.truthy(dql.css:find(".hw{font-weight:bold}", 1, true))
        Integration.state.renderer, Integration.state.widget = nil, nil
    end)

    it("asks for the next result to be laid out ahead, and drops it on close", function()
        local seen, dropped = {}, 0
        Integration.state.widget = function(_, r) return { kind = "web", html = r.mdict.html, free = function() end } end
        Integration.state.prefetch = function(d) seen[#seen + 1] = d.dict_index end
        Integration.state.dropPrefetch = function() dropped = dropped + 1 end
        local results = rd:startSdcv("apples", rd.enabled_dict_names, false)
        local dql = DictQuickLookup:new({ results = results })
        assert.same({ 1 }, seen)
        dql:changeDictionary(2)
        assert.same({ 1, 2 }, seen)
        dql:paintTo()
        assert.equal(1, dql.painted)
        assert.is_nil(dql.mdict_lookup_started) -- logged once
        dql:onCloseWidget()
        assert.equal(1, dropped)
        assert.is_true(dql.closed)
        Integration.state.widget, Integration.state.prefetch, Integration.state.dropPrefetch = nil, nil, nil
    end)
end)
