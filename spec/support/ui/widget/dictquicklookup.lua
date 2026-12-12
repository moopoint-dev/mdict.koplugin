-- Trimmed model of KOReader's DictQuickLookup widget switching.
local DictQuickLookup = {}
DictQuickLookup.__index = DictQuickLookup

function DictQuickLookup:new(o)
    o = setmetatable(o or {}, self)
    if o.init then o:init() end
    return o
end

function DictQuickLookup:init()
    local large_window = DictQuickLookup.temp_large_window_request
    self.temp_large_window = large_window and large_window.is_large_window
    self.dict_index = large_window and large_window.dict_index or 1
    if large_window then large_window.dict_index = nil end
    self.definition_widget = {}
    self:_instantiateScrollWidget()
end

function DictQuickLookup:setTemporaryLargeWindowMode()
    if self.temp_large_window then return false end
    DictQuickLookup.temp_large_window_request = { dict_index = self.dict_index, is_large_window = true }
    return self.ui.dictionary:onLookupWord(self.word, true, self.word_boxes, self.highlight, nil,
        function() self:onCloseWidget() end)
end

function DictQuickLookup:onCloseWidget() self.closed = true end

function DictQuickLookup:paintTo() self.painted = (self.painted or 0) + 1 end

function DictQuickLookup:addQueryWordToResult()
    local br = self.is_html and "<br/>" or "\n"
    self.definition = self.definition .. br .. "_______" .. br .. "(query : " .. self.word .. ")"
end

function DictQuickLookup:_instantiateScrollWidget()
    local r = self.results[self.dict_index]
    if r.is_html then
        self.shw_widget = { kind = "html", body = r.definition, free = function() end }
        self.text_widget = self.shw_widget
    else
        self.stw_widget = { kind = "text", text = r.definition, free = function() end }
        self.text_widget = self.stw_widget
    end
end

function DictQuickLookup:update()
    if self.text_widget and self.text_widget.free then self.text_widget:free() end
    local r = self.results[self.dict_index]
    if r.is_html and self.shw_widget then
        self.shw_widget.body = r.definition
    elseif not r.is_html and self.stw_widget then
        self.stw_widget.text = r.definition
    else
        self:_instantiateScrollWidget()
        self.definition_widget[1] = self.text_widget
        if r.is_html then self.stw_widget = nil else self.shw_widget = nil end
    end
end

function DictQuickLookup:changeDictionary(i)
    self.dict_index = i
    self:update()
end

return DictQuickLookup
