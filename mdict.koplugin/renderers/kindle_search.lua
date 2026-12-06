-- Serve compatible builds of the shared export scripts at their original MDD URLs.
-- Check the original bytes so another export's script with the same name keeps its
-- own implementation and data format.
local manifest = require("renderers/kindle-search/manifest")
local fs = require("mdict/fs")
local read = fs.readAll
local crc32 = require("mdict/zlib").crc32
local json = require("mdict/json")

local dir = debug.getinfo(1, "S").source:match("^@(.*)/[^/]+$") .. "/kindle-search/"
local polyfills = read(dir .. "polyfills.js") or ""
local scripts = {}
local SETTINGS_MARKER = "__MONOKAKIDO_SETTINGS__"
local Search = {}

-- Verify the shared code with the exporter's placeholder in place of the book data.
local function settings_template(source)
    local packed
    local template = source:gsub("(const packed = )({[^\r\n]+});", function(prefix, metadata)
        packed = metadata
        return prefix .. SETTINGS_MARKER .. ";"
    end, 1)
    return template, packed
end

function Search.build(path, data)
    local asset = manifest[path]
    if not asset then return end
    local original = data:gsub("%z+$", "")
    local packed
    if asset.packed then
        original, packed = settings_template(original)
        if not packed then return end
    end
    local build = asset.builds[crc32(0, original)]
    if build and #original == build.size then return build, packed end
end

function Search.script(path, data)
    local build, packed = Search.build(path, data)
    if not build then return data end

    local settings
    if packed then
        local ok, metadata = pcall(json.decode, packed)
        if not ok or type(metadata) ~= "table" or type(metadata.stem) ~= "string"
                or type(metadata.vertical) ~= "boolean" then
            return data
        end
        settings = json.encode({ stem = metadata.stem, vertical = metadata.vertical })
    end
    local code = scripts[build.name]
    if not code then
        local compiled = read(dir .. build.name)
        if not compiled then return data end
        code = polyfills .. "\n" .. compiled
        scripts[build.name] = code
    end
    if settings then
        return (code:gsub(SETTINGS_MARKER, function() return settings end, 1))
    end
    return code
end

--- File-backed equivalent of script(), for Android's resource bridge.
function Search.file(path, file, root)
    if not (file and manifest[path]) then return file end
    local original = read(file)
    if not original then return file end
    local compiled = Search.script(path, original)
    if compiled == original then return file end
    local name = string.format("%s-%08x.js", fs.basename(path), crc32(0, compiled))
    local target = root .. "/.script-compat/" .. name
    if fs.isFile(target) or fs.writeAtomic(target, compiled) then return target end
    return file
end

return Search
