-- Native controls for a dynamic dictionary result, in the query row above
-- the definition widget.
local SearchTabs = {}

local short_labels = {
    ["Collocation"] = "Colloc.", ["Compound Noun"] = "Comp.", ["Phrasal Verb"] = "PV",
    ["Full-Text"] = "Text", ["Example"] = "Ex.", ["Meanings"] = "Mean.", ["Phrase"] = "Phr.",
}
local mode_icons = { starts = "|··", ends = "··|", contains = "···", equals = "=", pattern = "*" }

local function header(dql)
    local query = dql.lookup_word_text
    if not (query and dql.dict_frame) then return end
    for _, container in ipairs(dql.dict_frame[1]) do
        local row = container[1]
        if type(row) == "table" and row[1] == query then return row end
    end
end

function SearchTabs.unmount(dql)
    local mounted = dql.mdict_search_tabs
    if not mounted then return end
    dql.mdict_search_tabs = nil
    for i, child in ipairs(mounted.header) do
        if child == mounted.strip then
            table.remove(mounted.header, i)
            break
        end
    end
    local footer = dql.button_table
    if footer.layout then
        for i, row in ipairs(footer.layout) do
            if row == mounted.buttons then
                table.remove(footer.layout, i)
                break
            end
        end
    end
    dql.lookup_word_text:setMaxWidth(mounted.query_width)
    mounted.strip:free()
    if footer.layout then footer:refocusWidget() end
end

local function show_menu(dql, anchor, items, select)
    local ButtonDialog = require("ui/widget/buttondialog")
    local UIManager = require("ui/uimanager")
    local Screen = require("device").screen
    local menu, buttons = nil, {}
    for _, item in ipairs(items) do
        buttons[#buttons + 1] = { {
            text = item.full_text or item.text,
            align = "left",
            font_size = item.font_size,
            checked_func = function() return item.selected end,
            callback = function()
                UIManager:close(menu)
                select(item.change)
            end,
        } }
    end
    menu = ButtonDialog:new{
        buttons = buttons,
        width = math.min(dql.content_width, Screen:scaleBySize(260)),
        anchor = function() return anchor.dimen:copy(), true end,
    }
    UIManager:show(menu)
end

-- Select visible tabs in dictionary order, reserving the active tab's space
-- first. The menu uses each tab's full caption, even when the button is short.
local function fit_tabs(tabs, available, gap, more, compact_more)
    local total, active = -gap
    for _, tab in ipairs(tabs) do
        total = total + tab.width + gap
        if tab.selected then active = tab end
    end
    for _, tab in ipairs(tabs) do
        if total <= available then break end
        if tab.short and tab.short_width < tab.width then
            total = total - tab.width + tab.short_width
            tab.text, tab.width = tab.short, tab.short_width
        end
    end
    if total <= available then return tabs end

    if active and active.width + gap + more.width > available then more = compact_more end
    local left = available - more.width - gap
    if left < 0 or active and active.width > left then
        more.text = active and active.text .. " ▾" or more.text
        more.width = available
        return {}, more, tabs
    end
    local visible, overflow = {}, {}
    if active then left = left - active.width - gap end
    for _, tab in ipairs(tabs) do
        if tab == active or tab.width <= left then
            visible[#visible + 1] = tab
            if tab ~= active then left = left - tab.width - gap end
        else
            overflow[#overflow + 1] = tab
        end
    end
    return visible, more, overflow
end

function SearchTabs.mount(dql, stop_sound)
    SearchTabs.unmount(dql)
    local box = dql.mdict_widget and dql.mdict_widget.htmlbox_widget
    local controls = box and box.search_controls
    if not (controls and controls.tabs) then return end
    local has_tabs = #controls.tabs > 0
    local has_modes = #(controls.modes or {}) > 1 or controls.caseSensitive ~= nil
    if not (has_tabs or has_modes) then return end
    local row = header(dql)
    if not row then return end

    local _ = require("gettext")
    local Blitbuffer = require("ffi/blitbuffer")
    local Button = require("ui/widget/button")
    local Font = require("ui/font")
    local Group = require("ui/widget/horizontalgroup")
    local HorizontalSpan = require("ui/widget/horizontalspan")
    local Size = require("ui/size")
    local TextWidget = require("ui/widget/textwidget")
    local UIManager = require("ui/uimanager")
    local query = dql.lookup_word_text
    local right, height = 0, row:getSize().h
    for i = 2, #row do
        if row[i].overlap_align == "right" then right = math.max(right, row[i]:getSize().w) end
    end
    local room = row:getSize().w - right
    local gap, padding = Size.padding.small, Size.padding.default
    if room <= 2 * padding + gap then return end
    local font_size = math.min(16, TextWidget:getFontSizeToFitHeight("cfont", height, 0))
    local face = Font:getFace("cfont", font_size)
    local function width(text, bold)
        local label = TextWidget:new{ text = text, face = face, bold = bold, padding = 0 }
        local w = label:getSize().w + 2 * padding
        label:free()
        return math.max(height, w)
    end

    local more, compact_more = { text = _("More") .. " ▾" }, { text = "… ▾" }
    more.width, compact_more.width = width(more.text), width(compact_more.text)
    local mode_text, modes = nil, {}
    for _, mode in ipairs(controls.modes or {}) do
        local icon = mode_icons[mode.id]
        modes[#modes + 1] = { text = icon and icon .. "  " .. mode.label or mode.label,
                              font_size = font_size, selected = mode.selected, change = { mode = mode.id } }
        if mode.selected then mode_text = (icon or mode.label) .. " ▾" end
    end
    if controls.caseSensitive ~= nil then
        modes[#modes + 1] = { text = _("Case sensitive"), font_size = font_size, selected = controls.caseSensitive,
                              change = { exactCase = not controls.caseSensitive } }
    end
    local mode_width = has_modes and width(mode_text or "▾") + gap or 0
    local compact_header = has_tabs and mode_width > 0 and room < mode_width + 2 * height + gap
    if compact_header then
        mode_width = 0
    elseif not has_tabs and room < mode_width + height + gap then
        mode_text = "▾"
        mode_width = math.min(width(mode_text) + gap, room - gap)
    end

    local tabs, compact_width, active_width = {}, has_tabs and -gap or 0, 0
    for _, tab in ipairs(controls.tabs) do
        local suffix = " " .. tostring(tab.count)
        local text = tab.label .. suffix
        local short = short_labels[tab.label]
        short = short and short .. suffix
        local full = width(text, tab.selected)
        local compact = short and width(short, tab.selected) or full
        tabs[#tabs + 1] = { text = text, full_text = text, width = full, short = short, short_width = compact,
                           selected = tab.selected, change = { tab = tab.id } }
        compact_width = compact_width + math.min(full, compact) + gap
        if tab.selected then active_width = compact end
    end
    local required_tabs = math.min(compact_width, active_width + compact_more.width + gap)
    local min_query = math.min(query:getSize().w, height, math.max(1, room - mode_width - height - gap))
    local query_width = math.max(room - mode_width - compact_width - gap, math.floor(room * 0.30))
    query_width = math.min(query_width, room - mode_width - required_tabs - gap)
    query_width = math.max(min_query, query_width)
    local original_width = query.max_width
    query:setMaxWidth(query_width)
    local offset = query:getSize().w + gap
    local visible, overflow_button, overflow = tabs
    if has_tabs then
        local tab_space = room - offset - mode_width
        if tab_space <= 2 * padding then
            query:setMaxWidth(original_width)
            return
        end
        if compact_header then
            visible, overflow = {}, tabs
            overflow_button = { text = more.text, width = math.min(more.width, tab_space) }
            for _, mode in ipairs(modes) do overflow[#overflow + 1] = mode end
        else
            visible, overflow_button, overflow = fit_tabs(tabs, tab_space, gap, more, compact_more)
        end
    end

    local strip = Group:new{ align = "center", overlap_offset = { offset, 0 } }
    local buttons = {}
    local function select(change)
        UIManager:nextTick(function()
            if box.freed or not dql.mdict_widget or dql.mdict_widget.htmlbox_widget ~= box then return end
            if stop_sound then stop_sound() end
            box:selectSearch(change, function()
                if box.freed or not dql.mdict_widget or dql.mdict_widget.htmlbox_widget ~= box then return end
                SearchTabs.mount(dql, stop_sound)
                UIManager:setDirty(dql, function() return "partial", dql.dict_frame.dimen end)
            end)
        end)
    end
    local function add(spec, activate)
        local button
        button = Button:new{
            text = spec.text,
            width = spec.width,
            height = height,
            padding_h = padding,
            padding_v = 0,
            bordersize = 0,
            text_font_size = font_size,
            text_font_bold = spec.selected or false,
            avoid_text_truncation = false,
            background = spec.selected and Blitbuffer.COLOR_LIGHT_GRAY or nil,
            show_parent = dql,
            callback = function() activate(button) end,
        }
        if #strip > 0 then strip[#strip + 1] = HorizontalSpan:new{ width = gap } end
        strip[#strip + 1] = button
        buttons[#buttons + 1] = button
    end
    if mode_width > 0 then
        add({ text = mode_text or "▾", width = mode_width - gap }, function(button)
            show_menu(dql, button, modes, select)
        end)
    end
    for _, tab in ipairs(visible) do
        add(tab, function() if not tab.selected then select(tab.change) end end)
    end
    if overflow_button then
        add(overflow_button, function(button)
            show_menu(dql, button, overflow, select)
        end)
    end
    row[#row + 1] = strip
    dql.mdict_search_tabs = { header = row, strip = strip, buttons = buttons, query_width = original_width }
    if dql.button_table.layout then
        table.insert(dql.button_table.layout, 1, buttons)
        dql.button_table:refocusWidget()
    end
end

return SearchTabs
