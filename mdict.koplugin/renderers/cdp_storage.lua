-- Keep dictionary localStorage across restarts of the Kindle's temporary browser profile.
local fs = require("mdict/fs")
local json = require("mdict/json")

local Storage = {}
Storage.__index = Storage
Storage.MAX_BYTES = 64 * 1024 -- dictionary preferences

local function snapshot(path)
    local size = fs.stat(path)
    if size and size <= Storage.MAX_BYTES then
        local ok, items = pcall(json.decode, fs.readAll(path) or "")
        if ok and type(items) == "table" then
            local prefs = {}
            for key, value in pairs(items) do
                if type(key) == "string" and type(value) == "string" then prefs[key] = value end
            end
            return prefs
        end
    end
    return {}
end

function Storage.new(dir)
    return setmetatable({ dir = dir, books = {} }, Storage)
end

function Storage:restore(host, html)
    local id = host:match("^([a-z0-9%-]+%-[0-9a-f]+)%.mdict%.local$")
    if not id then return html end
    local book = self.books[host]
    if not book then
        local path = self.dir .. "/" .. id .. ".json"
        book = { path = path, items = snapshot(path) }
        self.books[host] = book
    end
    local items = book.items
    if not next(items) then return html end
    local data = json.encode(json.encode(items)):gsub("<", "\\u003c")
    local script = "<script>(function(){try{var prefs=JSON.parse(" .. data .. ");"
        .. "Object.keys(prefs).forEach(function(k){localStorage.setItem(k,prefs[k])});"
        .. "}catch(e){}})()</script>"
    return (html:gsub("</head>", function() return script .. "</head>" end, 1))
end

function Storage:changed(event, p)
    local origin = p.storageId
    local host = origin and origin.isLocalStorage and (origin.securityOrigin or ""):match("^https://([^/]+)$")
    local book = host and self.books[host]
    if not book then return end
    local key, value = p.key, p.newValue
    if event == "domStorageItemsCleared" then
        book.items = {}
        os.remove(book.path)
    elseif type(key) == "string" and #key <= Storage.MAX_BYTES then
        if event == "domStorageItemRemoved" then value = nil end
        if (value ~= nil and (type(value) ~= "string" or #value > Storage.MAX_BYTES))
                or value == book.items[key] then return end
        local previous = book.items[key]
        book.items[key] = value
        local data = json.encode(book.items)
        if #data > Storage.MAX_BYTES or not fs.writeAtomic(book.path, data) then
            book.items[key] = previous
        end
    end
end

return Storage
