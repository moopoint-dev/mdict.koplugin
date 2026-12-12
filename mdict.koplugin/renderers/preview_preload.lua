-- The last Monokakido launcher with a rendered tab preview. Keeping this small
-- cache lets an idle warm-up use extracted files without opening the archives.
local fs = require("mdict/fs")
local json = require("mdict/json")

local Preload = {}
local NAME = "/monokakido-preview.json"
local MAX_BYTES = 32 * 1024

local function revision(d)
    local size, mtime = fs.stat(d.path)
    if size then return size .. " " .. mtime .. "\n" .. d:resourceStamp() end
end

local function is_launcher(html)
    return type(html) == "string" and #html <= MAX_BYTES and html:find("data-mk-dynamic-command", 1, true)
end

function Preload.isCurrent(d, hint)
    return hint.revision == revision(d)
end

function Preload.exists(library)
    return fs.isFile(library.cache_dir .. NAME)
end

function Preload.read(library)
    local path = library.cache_dir .. NAME
    local size = fs.stat(path)
    if not size or size > MAX_BYTES then return end
    local ok, hint = pcall(json.decode, fs.readAll(path) or "")
    if not (ok and type(hint) == "table" and hint.version == 1 and type(hint.id) == "string"
            and type(hint.revision) == "string" and is_launcher(hint.html) and type(hint.stylesheets) == "table"
            and type(hint.round_sheets) == "table" and type(hint.flat_sheets) == "table"
            and (hint.css_families == nil or type(hint.css_families) == "table")) then return end
    local d = library:byId(hint.id)
    if not d or not Preload.isCurrent(d, hint) then return end
    for _, sheet in ipairs(hint.stylesheets) do
        if type(sheet) ~= "string" or not fs.isFile(d.res_dir .. "/" .. sheet) then return end
    end
    return d, hint
end

function Preload.remember(d, html, doc, browser_major)
    if not is_launcher(html) then return end
    local rev = revision(d)
    if not rev then return end
    local path = d.cache_dir .. NAME
    local data = json.encode({
        version = 1, id = d.id, revision = rev, html = html, browser_major = browser_major,
        stylesheets = doc.stylesheets, round_sheets = doc.round_sheets, flat_sheets = doc.flat_sheets,
        css_families = doc.css_families,
    })
    if #data <= MAX_BYTES and (fs.stat(path) ~= #data or data ~= fs.readAll(path)) then
        fs.writeAtomic(path, data)
    end
end

return Preload
