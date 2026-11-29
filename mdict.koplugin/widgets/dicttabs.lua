-- Native search index buttons in a DictQuickLookup. Each panel uses the popup's
-- regular definition widget, and the result picker keeps the grouped result.
local DictTabs = {}

function DictTabs.result(dql)
    local result = dql.results and dql.results[dql.dict_index]
    if not (result and result.mdict_tabs) then return result end
    local selected = dql.mdict_selected_tabs and dql.mdict_selected_tabs[result] or result.mdict_tabs.default
    return result.mdict_tabs[selected].result or result, result, selected
end

local function make_bar(dql, group, selected)
    local Blitbuffer = require("ffi/blitbuffer")
    local ButtonTable = require("ui/widget/buttontable")
    local CenterContainer = require("ui/widget/container/centercontainer")
    local Geom = require("ui/geometry")
    local Screen = require("device").screen
    local columns = math.max(1, math.floor(dql.content_width / Screen:scaleBySize(100)))
    local rows = {}
    for i, tab in ipairs(group.mdict_tabs) do
        local row = math.floor((i - 1) / columns) + 1
        rows[row] = rows[row] or {}
        rows[row][#rows[row] + 1] = {
            text = tab.label,
            font_size = 16,
            font_bold = i == selected,
            background = i == selected and Blitbuffer.COLOR_LIGHT_GRAY or nil,
            callback = function()
                if i == selected then return end
                dql.mdict_selected_tabs = dql.mdict_selected_tabs or {}
                dql.mdict_selected_tabs[group] = i
                dql:changeDictionary(dql.dict_index)
            end,
        }
    end
    local buttons = ButtonTable:new{ width = dql.content_width, buttons = rows, show_parent = dql }
    buttons.key_events = {} -- the popup's own focus manager includes these buttons
    return CenterContainer:new{
        dimen = Geom:new{ w = dql.content_width, h = buttons:getSize().h },
        buttons,
    }
end

--- Reserve room for the bar before making the definition widget. Keep the popup's
-- height and position stable when moving between ordinary and tabbed results.
function DictTabs.prepare(dql)
    local active, group, selected = DictTabs.result(dql)
    local previous = dql.mdict_tab_bar
    if not (previous or group) then return end
    if group then
        dql.definition = active.definition
        dql.css = active.css
        if dql.dict_index == 1 then dql:addQueryWordToResult() end
        dql.mdict_definition_height = dql.mdict_definition_height or dql.definition_height
        local bar = make_bar(dql, group, selected)
        dql.mdict_tab_bar = bar
        dql.definition_height = math.max(1, dql.mdict_definition_height - bar:getSize().h)
    else
        dql.definition_height = dql.mdict_definition_height
        dql.mdict_definition_height, dql.mdict_tab_bar = nil, nil
    end
    return previous
end

--- Place the bar directly above KOReader's definition container so only the
-- definition is paged, selectable, or used to handle entry links.
function DictTabs.mount(dql, previous)
    local bar = dql.mdict_tab_bar
    if not (bar or previous) then return end
    local layout = dql.dict_frame[1]
    local footer = dql.button_table
    if previous then
        for i, child in ipairs(layout) do
            if child == previous then
                table.remove(layout, i)
                break
            end
        end
        if footer.layout then
            for _ = 1, #previous[1].buttons_layout do table.remove(footer.layout, 1) end
        end
        previous:free()
    end
    for i, container in ipairs(layout) do
        if container[1] == dql.definition_widget then
            container.dimen.h = dql.definition_widget:getSize().h
            if bar then
                bar.dimen.w = container.dimen.w
                table.insert(layout, i, bar)
                if footer.layout then
                    for j, row in ipairs(bar[1].buttons_layout) do table.insert(footer.layout, j, row) end
                end
            end
            layout:resetLayout()
            break
        end
    end
    if footer.layout then footer:refocusWidget() end
end

return DictTabs
