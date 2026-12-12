-- Checks the search indexes of known HKOUP and Monokakido exports. A missing
-- answer (unrecognized script, unavailable resource or timeout) keeps the page.
local fs = require("mdict/fs")
local Compat = require("renderers/kindle_search")
local builds = require("renderers/kindle-search/manifest")

local Probe = {}
local dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$")
local compiled = dir .. "/kindle-search/"
local document, files
local asset_version = 0
local RECENT_QUERIES = 8

local HK = "hkoup-search.js"
local MK = "monokakido-search.js"
local MK_NESTED = "monokakido-search/search.js"
local MK_MATCHER = "monokakido-search/matcher.js"
local MK_OXFORD = "monokakido-search/oald-word.js"
local index_dirs = { hkoup = "hkoup-index/", monokakido = "monokakido-search/" }

local function probe_document()
    if document then return document, files end
    local names = {}
    local map = { ["polyfills.js"] = compiled .. "polyfills.js", ["probe-v1.js"] = dir .. "/probe-v1.js" }
    for _, path in ipairs({ HK, MK_MATCHER, MK_OXFORD }) do
        for _, build in pairs(builds[path].builds) do
            local name = build.probe or build.name
            if not map[name] then
                map[name] = compiled .. name
                names[#names + 1] = name
            end
        end
    end
    table.sort(names)
    local html = {
        '<!doctype html><meta charset="utf-8">',
        '<script src="/__file__/polyfills.js"></script>',
        '<script src="/__file__/probe-v1.js"></script>',
    }
    for _, name in ipairs(names) do
        html[#html + 1] = ('<script data-mdict-module="%s" src="/__file__/%s"></script>'):format(name, name)
    end
    document, files = table.concat(html), map
    return document, files
end

local function matching_build(dict, path)
    local file = dict:resource(path)
    local source = file and fs.readAll(file)
    if source then return Compat.build(path, source) end
end

local function plan_for(candidate)
    local dict, kind, record = candidate.dict, candidate.search.kind, candidate.record
    if dict.search_probe_plan then return dict.search_probe_plan end
    local launcher
    for path in record:gmatch([=[<script[^>]*%ssrc%s*=%s*["']([^"']+)["']]=]) do
        if (kind == "hkoup" and path == HK) or (kind == "monokakido" and (path == MK or path == MK_NESTED)) then
            launcher = path
            break
        end
    end
    if not launcher then return end
    local plan = { kind = kind }
    if kind == "monokakido" then
        -- The launcher identifies the search format. The Equals probe runs
        -- the separate matcher against the versioned index.
        local matcher = matching_build(dict, MK_MATCHER)
        if not matcher then return end
        plan.matcher = matcher.name
        if record:find("OALD10.E", 1, true) then
            local oald = matching_build(dict, MK_OXFORD)
            plan.oald = oald and oald.name
        end
    else
        local build = matching_build(dict, launcher)
        plan.matcher = build and build.probe
    end
    if not plan.matcher then return end
    asset_version = asset_version + 1
    plan.asset_version = asset_version
    dict.search_probe_plan = plan
    return plan
end

local function remember(dict, query, hit)
    local recent = dict.search_probe_recent or { answers = {}, queries = {} }
    if recent.answers[query] == nil then
        local queries = recent.queries
        queries[#queries + 1] = query
        if #queries > RECENT_QUERIES then recent.answers[table.remove(queries, 1)] = nil end
    end
    recent.answers[query] = hit
    dict.search_probe_recent = recent
end

function Probe.run(renderer, candidates, tick)
    local matches, books, jobs, roots = {}, {}, {}, {}
    for _, candidate in ipairs(candidates) do
        if tick then tick() end
        local dict, search = candidate.dict, candidate.search
        local recent = dict.search_probe_recent
        local hit = recent and recent.answers[search.query]
        if hit ~= nil then
            matches[dict.id] = hit
        else
            local ok, plan = pcall(plan_for, candidate)
            if ok and plan then
                books[#books + 1] = { kind = plan.kind, query = search.query,
                    matcher = plan.matcher, oald = plan.oald, assetVersion = plan.asset_version }
                local prefix = index_dirs[plan.kind]
                jobs[#jobs + 1] = { dict = dict, query = search.query, prefix = prefix }
                roots[#jobs] = dict.res_dir and dict.res_dir .. "/" .. prefix or ""
            end
        end
    end
    if #jobs == 0 then return matches end
    local html, assets = probe_document()
    local checked, err = renderer:probeSearch(html, assets, books, function(index, name)
        local job = jobs[index]
        if job then return job.dict:resource(job.prefix .. name .. ".js") end
    end, roots)
    for index, job in ipairs(jobs) do
        local hit = checked and checked[tostring(index)]
        if type(hit) == "boolean" then
            matches[job.dict.id] = hit
            remember(job.dict, job.query, hit)
        end
    end
    return matches, err
end

return Probe
