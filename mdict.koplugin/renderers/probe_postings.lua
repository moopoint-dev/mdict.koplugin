-- Selects exact keys from compact Monokakido posting and lemma shards. The
-- accepted format mirrors the Android selector in ProbePostings.java.
local M = {}
local OPEN, CLOSE = "monokakidoSearch.put([", "]);"
local LEMMA_OPEN, LEMMA_CLOSE = "monokakidoSearch.put({", "});"
local MIN_BYTES, MAX_BYTES = 32 * 1024, 8 * 1024 * 1024
local byte = string.byte

local function digit(ch)
    return ch >= 48 and ch <= 57
end

local function quoted(data, pos, limit, escapes)
    if pos >= limit or byte(data, pos) ~= 34 then return end
    pos = pos + 1
    while pos < limit do
        local ch = byte(data, pos)
        if ch == 34 then return pos end
        if ch < 32 then return end
        if ch == 92 then
            if not escapes or pos + 1 >= limit then return end
            pos = pos + 1
            local escape = data:sub(pos, pos)
            if escape == "u" then
                if pos + 4 >= limit or not data:match("^%x%x%x%x", pos + 1) then return end
                pos = pos + 4
            elseif not ('"\\/bfnrt'):find(escape, 1, true) then
                return
            end
        end
        pos = pos + 1
    end
end

local function postings(data, pos, limit)
    if pos + 1 >= limit or byte(data, pos) ~= 91 then return end
    pos = pos + 1
    if byte(data, pos) == 93 then return pos + 1 end
    while pos < limit do
        local first = byte(data, pos)
        if not digit(first) then return end
        pos = pos + 1
        if first ~= 48 then
            while pos < limit and digit(byte(data, pos)) do pos = pos + 1 end
        end
        if pos >= limit then return end
        local delimiter = byte(data, pos)
        if delimiter == 93 then return pos + 1 end
        if delimiter ~= 44 then return end
        pos = pos + 1
    end
end

local function shard_bounds(data, open, close)
    local size = #data
    if size < MIN_BYTES or size > MAX_BYTES or data:sub(1, #open) ~= open then return end
    local last = size
    while last > #open do
        local ch = byte(data, last)
        if ch ~= 32 and ch ~= 9 and ch ~= 10 and ch ~= 13 then break end
        last = last - 1
    end
    local limit = last - #close + 1
    local pos = #open + 1
    if limit < pos or data:sub(limit, last) ~= close then return end
    return pos, limit
end

local function term_keys(terms)
    local keys, lengths = {}, {}
    for _, term in ipairs(terms) do
        if term == "" or #term > 1024 or term:find("\239\191\189", 1, true) then return end
        keys[term], lengths[#term] = true, true
    end
    return keys, lengths
end

--- Validates the entire shard and returns just its matching rows. A nil return
-- keeps the full response, including for alternate layouts or escaped keys.
function M.select(data, terms)
    local pos, limit = shard_bounds(data, OPEN, CLOSE)
    if not pos then return end
    local keys, lengths = term_keys(terms)
    if not keys then return end

    local rows = {}
    while pos < limit do
        local row = pos
        if byte(data, pos) ~= 91 then return end
        local key_start = pos + 2
        local key_end = quoted(data, pos + 1, limit, false)
        if not key_end or key_end + 1 >= limit or byte(data, key_end + 1) ~= 44 then return end
        local include = lengths[key_end - key_start] and keys[data:sub(key_start, key_end - 1)]
        pos = postings(data, key_end + 2, limit)
        if not pos or pos >= limit then return end
        if byte(data, pos) == 44 then
            local spelling_end = quoted(data, pos + 1, limit, true)
            if not spelling_end or spelling_end + 1 >= limit then return end
            pos = spelling_end + 1
        end
        if byte(data, pos) ~= 93 then return end
        if include then rows[#rows + 1] = data:sub(row, pos) end
        pos = pos + 1
        if pos == limit then break end
        if pos + 1 >= limit or byte(data, pos) ~= 44 then return end
        pos = pos + 1
    end
    return OPEN .. table.concat(rows, ",") .. CLOSE
end

--- Keeps only the requested members of a compact inflection-to-lemma map.
-- Keep their source order, including duplicates, so JSON's last value wins.
function M.selectLemmas(data, terms)
    local pos, limit = shard_bounds(data, LEMMA_OPEN, LEMMA_CLOSE)
    if not pos then return end
    local keys, lengths = term_keys(terms)
    if not keys then return end

    local members = {}
    while pos < limit do
        local key_end = quoted(data, pos, limit, false)
        if not key_end or key_end + 1 >= limit or byte(data, key_end + 1) ~= 58 then return end
        local value_end = quoted(data, key_end + 2, limit, true)
        if not value_end then return end
        if lengths[key_end - pos - 1] and keys[data:sub(pos + 1, key_end - 1)] then
            members[#members + 1] = data:sub(pos, value_end)
        end
        pos = value_end + 1
        if pos == limit then break end
        if pos + 1 >= limit or byte(data, pos) ~= 44 then return end
        pos = pos + 1
    end
    return LEMMA_OPEN .. table.concat(members, ",") .. LEMMA_CLOSE
end

return M
