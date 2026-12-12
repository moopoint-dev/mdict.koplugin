local helper = require("spec.helper")
local Dictionary = require("mdict/dictionary")
local fs = require("mdict/fs")
local Preload = require("renderers/preview_preload")

describe("idle preview source", function()
    it("uses the saved launcher only while its dictionary and cached stylesheet are current", function()
        local root = helper.tmpdir("preview-source")
        local mdx, mdd = root .. "/book.mdx", root .. "/book.mdd"
        assert(fs.writeAtomic(mdx, "dictionary"))
        assert(fs.writeAtomic(mdd, "resources"))
        local d = Dictionary.new({ path = mdx, cache_dir = root })
        local library = { cache_dir = root, byId = function(_, id) if id == d.id then return d end end }
        local css = d.res_dir .. "/book.css"
        local doc = { stylesheets = { "book.css" }, round_sheets = {}, flat_sheets = {} }
        local html = '<div data-mk-dynamic-command="book"></div>'
        Preload.remember(d, html, doc, 109)
        assert.is_nil(Preload.read(library))
        assert(fs.writeAtomic(css, ""))
        local book, hint = Preload.read(library)
        assert.equal(d, book)
        assert.equal(html, hint.html)
        assert.is_nil(hint.query)
        assert.is_nil(d.files)

        assert(fs.writeAtomic(mdd, "updated resources"))
        assert.is_false(Preload.isCurrent(d, hint))
        assert.is_nil(Preload.read(library))
    end)
end)
