-- Search commands exported as MDX entries. The browser runs the matching code
-- and reads its companion MDD in the result's own dictionary.
local Search = {}
local Html = require("mdict/html")
local commands = {
    { key = ":hkoup-search", marker = "data-hkoup-search-command", kind = "hkoup" },
    { key = ":monokakido-search", marker = "data-mk-dynamic-command", kind = "monokakido" },
}

--- Recognizes a launcher record, even when the requested key has a fragment.
function Search.of(entry)
    if entry.search then return entry.search end
    for _, spec in ipairs(commands) do
        if entry.record:find(spec.marker, 1, true) then return { kind = spec.kind } end
    end
    if entry.record:find('^%s*<div data%-mk%-search%-query=')
            or entry.record:find('^%s*<div data%-mk%-search%-route=') then
        return { kind = "monokakido" }
    end
end

--- The article behind a single search row. A row with an anchor or an ambiguous
-- destination stays a link so KOReader can open it normally.
function Search.inlineArticle(dict, href)
    local key = href:match("^entry://([^#]+)$") or href:match("^bword://([^#]+)$")
    if not key then return end
    local entries = dict:lookup(Html.decodeLinkTarget(key), { exact = true })
    if not entries then return end
    local article
    for _, entry in ipairs(entries) do
        if entry.anchor then return end
        if not Search.of(entry) then
            if article then return end
            article = entry
        end
    end
    return article and dict:entryHtml(article.record)
end

function Search.launch(dict, input)
    -- A typed command such as :about uses its own MDX entry.
    if input.query:find("^%s*:") then return end
    local command = dict.search_command
    if command == nil then
        command = false
        for _, spec in ipairs(commands) do
            local entries = dict:lookup(spec.key)
            if not entries then return end
            for _, entry in ipairs(entries) do
                if entry.key == spec.key and not entry.anchor and entry.record:find(spec.marker, 1, true) then
                    command = { key = spec.key, record = entry.record, kind = spec.kind }
                    break
                end
            end
            if command then break end
        end
        dict.search_command = command
    end
    if not command then return end
    local view
    if input.previous and input.previous.id == dict.id then
        local old = input.previous.view
        view = { tab = old.tab, mode = old.mode, scope = old.scope, exactCase = old.exactCase }
    elseif command.kind == "monokakido" then
        -- Start a fresh lookup with the default landing-page controls.
        view = { mode = "starts", scope = 0, exactCase = false }
    end
    return {
        key = command.key, record = command.record,
        search = { kind = command.kind, query = input.query, view = view },
    }
end

return Search
