-- Monokakido tab pages refer to records that also match the lookup word.
-- Their member IDs are scoped to the same export, including for ordinary article keys.
local Html = require("mdict/html")

local Monokakido = {}

local entities = { amp = "&", lt = "<", gt = ">", quot = '"', ["#x27"] = "'", ["#39"] = "'" }
local function unescape(text)
    return (text:gsub("&([#%w]+);", entities))
end

local function read_tabs(entry)
    local namespace = entry.key:match("^(MONOKAKIDO:%d+):SearchTabs:%d+$")
    if not namespace or entry.anchor then return end
    local owner, attrs = entry.record:match('<div class="mk%-search%-tabs" data%-mk%-search%-dictionary="([^"]+)"([^>]*)>')
    if owner ~= namespace then return end
    local nav = entry.record:match('<nav class="mk%-search%-tablist"[^>]*>(.-)</nav>')
    if not nav then return end

    local primary = unescape(attrs:match(' data%-mk%-primary%-label="([^"]+)"') or "Word")
    local tabs = { default = 1 }
    for attributes, label in nav:gmatch("<a%s+([^>]+)>(.-)</a>") do
        local target = attributes:match('^href="entry://([^"]+)"')
        local members = attributes:match(' data%-mk%-members="([^"]+)"')
        if not target or not members or label == "" then return end
        local ids = {}
        for id in members:gmatch("%S+") do
            if not id:match("^%-?%d+$") then return end
            ids[#ids + 1] = namespace .. "/" .. id
        end
        if #ids == 0 then return end
        label = unescape(label)
        tabs[#tabs + 1] = { label = label, target = Html.decodeLinkTarget(unescape(target)), ids = ids }
        if label == primary then tabs.default = #tabs end
    end
    if #tabs > 0 then return tabs end
end

local function collect_members(members, entries)
    for _, entry in ipairs(entries) do
        local id, body = entry.record:match('^%s*<template data%-mk%-search%-record="(MONOKAKIDO:%d+/%-?%d+)"></template>()')
        if id and not entry.anchor and not members[id]
                and entry.record:find('<template data-mk-search-record-end></template>', body, true) then
            members[id] = entry
        end
    end
end

local function load_tabs(tabs, members, dict)
    for _, tab in ipairs(tabs) do
        for _, id in ipairs(tab.ids) do
            if not members[id] then
                -- A direct link to the tab page, or the lookup limit, can leave members out.
                local entries = dict:lookup(tab.target, { limit = math.max(dict.MAX_RESULTS, #tab.ids) })
                collect_members(members, entries or {})
                break
            end
        end
        tab.entries = {}
        for i, id in ipairs(tab.ids) do
            local member = members[id]
            if not member then return false end
            tab.entries[i] = member
        end
    end
    return true
end

--- Consumes the members of complete tab pages. Incomplete pages keep their entry links
-- and any hits already found. Direct searches for an individual article or list still work.
function Monokakido.group(entries, dict)
    local pages = {}
    for i, entry in ipairs(entries) do pages[i] = read_tabs(entry) end
    if not next(pages) then return entries end

    local members, consumed = {}, {}
    collect_members(members, entries)
    for i, entry in ipairs(entries) do
        local tabs = pages[i]
        if tabs and load_tabs(tabs, members, dict) then
            entry.tabs = tabs
            for _, tab in ipairs(tabs) do
                for _, member in ipairs(tab.entries) do consumed[member] = true end
            end
        end
    end

    local results = {}
    for _, entry in ipairs(entries) do
        if not consumed[entry] then results[#results + 1] = entry end
    end
    return results
end

return Monokakido
