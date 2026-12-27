-- A paginated summary stays visible while each field gets its own native
-- input or picker. Remote labels never share the keyboard's height budget.
local InputDialog = require("ui/widget/inputdialog")
local KeyValuePage = require("ui/widget/keyvaluepage")
local ButtonDialog = require("ui/widget/buttondialog")
local UIManager = require("ui/uimanager")
local Windows = require("gota_windows")
local UIBuilder = require("gota_ui_builder")
local Raindrop = require("gota_raindrop")
local _ = require("gota_gettext")

local SearchDialog = {}

local quick_filters = {
    { "important", _("Favorites") },
    { "notag", _("No tags") },
    { "file", _("Uploaded files") },
    { "reminder", _("Has reminder") },
    { "cache_ready", _("Web copy ready") },
}

local types = {
    { "link", _("Web link") }, { "article", _("Article") }, { "image", _("Image") },
    { "video", _("Video") }, { "audio", _("Audio") }, { "document", _("Document") },
}

local function trim(value)
    return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

function SearchDialog.show(dialogs, facets, initial, callbacks)
    local owner, page = dialogs.parent
    initial = initial or {}
    facets = facets or {}
    local state = {
        term = trim(initial.term), tag = trim(initial.tag), type = trim(initial.type),
        match = initial.match == "any" and "any" or "all",
        quick = {}, more = {},
    }
    for _, choice in ipairs(quick_filters) do
        state.quick[choice[1]] = initial.quick and initial.quick[choice[1]] == true
    end
    for _, key in ipairs({ "exclude_tag", "exclude_type", "created", "last_update" }) do
        state.more[key] = trim(initial.more and initial.more[key])
    end

    local type_counts, type_names = {}, {}
    for _, facet in ipairs(facets.types or {}) do type_counts[facet._id] = tonumber(facet.count) end
    for _, choice in ipairs(types) do type_names[choice[1]] = choice[2] end

    local function submit()
        local filters, err = Raindrop.searchFilters(state)
        if not filters then callbacks.notify(err, 3) return end
        UIManager:close(page)
        callbacks.on_search(state, filters)
    end

    local rows
    local function refresh()
        page.kv_pairs = rows()
        page:goToPage(page.show_page)
    end
    local function set(target, key, value)
        target[key] = value
        refresh()
    end

    local function edit(target, key, title, hint, date)
        local editor
        editor = InputDialog:new{
            title = title, input = target[key], input_hint = hint,
            buttons = {{
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(editor) end },
                { text = _("Save"), is_enter_default = true, callback = function()
                    local value = trim(editor:getInputText())
                    if date and value ~= "" and not Raindrop.normalizeDateExpression(value) then
                        callbacks.notify(_("Invalid date filter; use YYYY, YYYY-MM, or YYYY-MM-DD"), 3)
                        return
                    end
                    UIManager:close(editor)
                    set(target, key, value)
                end },
            }},
        }
        Windows.show(owner, "filter_editor", editor)
        editor:onShowKeyboard()
    end

    local function choose(target, key, title, is_tag)
        local picker
        local items = {}
        local function add(value, label, count)
            items[#items + 1] = {
                text = label, mandatory = count and tostring(count),
                callback = function()
                    UIManager:close(picker)
                    set(target, key, value)
                end,
            }
        end
        if is_tag then
            items[1] = { text = _("Enter tag"), callback = function()
                UIManager:close(picker)
                edit(target, key, title, _("Tag (e.g., 'guides')"))
            end }
        end
        add("", _("Clear filter"))
        if is_tag then
            -- Keep the same top-ten scope as before. Other tags can be typed.
            local tags = facets.tags or {}
            for i = 1, math.min(10, #tags) do
                local tag = tags[i]
                add(tag._id, tag._id, tonumber(tag.count))
            end
        else
            for _, choice in ipairs(types) do add(choice[1], choice[2], type_counts[choice[1]]) end
        end
        picker = UIBuilder:new():createMenu(title, items)
        Windows.show(owner, "filter_picker", picker)
    end

    local function toggleQuick()
        local picker
        local buttons = {}
        for _, choice in ipairs(quick_filters) do
            local key = choice[1]
            buttons[#buttons + 1] = {{
                text = choice[2],
                checked_func = function() return state.quick[key] end,
                callback = function() state.quick[key] = not state.quick[key] end,
            }}
        end
        buttons[#buttons + 1] = {{ text = _("Close"), id = "close",
            callback = function() picker:onClose() end }}
        picker = ButtonDialog:new{ title = _("Quick filters"), buttons = buttons, tap_close_callback = refresh }
        Windows.show(owner, "filter_picker", picker)
    end

    rows = function()
        local more = state.more
        local count = 0
        for _, enabled in pairs(state.quick) do if enabled then count = count + 1 end end
        local function field(label, value, callback)
            return { label, value and value ~= "" and value or "—", callback = callback }
        end
        local function summary()
            dialogs:showText(_("Search criteria"), callbacks.build_summary(state))
        end
        local summary_row = field(_("Summary"), _("Search criteria") .. " ›", summary)
        summary_row.hold_callback = summary
        summary_row.separator = true
        return {
            field(_("Search"), "›", submit),
            summary_row,
            field(_("Text"), state.term, function() edit(state, "term", _("Text"), _("Search term (optional)")) end),
            field(_("Tag"), state.tag, function() choose(state, "tag", _("Tag"), true) end),
            field(_("Type"), type_names[state.type], function() choose(state, "type", _("Type")) end),
            field(_("Quick filters"), tostring(count), toggleQuick),
            field(_("Match"), state.match == "any" and _("Any") or _("All"), function()
                set(state, "match", state.match == "any" and "all" or "any")
            end),
            field(_("Exclude tag"), more.exclude_tag, function() choose(more, "exclude_tag", _("Exclude tag"), true) end),
            field(_("Exclude type"), type_names[more.exclude_type], function() choose(more, "exclude_type", _("Exclude type")) end),
            field(_("Created"), more.created, function()
                edit(more, "created", _("Created"), _("Created date: >YYYY-MM-DD"), true)
            end),
            field(_("Updated"), more.last_update, function()
                edit(more, "last_update", _("Updated"), _("Updated date: <YYYY-MM-DD"), true)
            end),
            field(_("Clear filters"), "›", function()
                state.term, state.tag, state.type, state.match = "", "", "", "all"
                for key in pairs(state.quick) do state.quick[key] = false end
                for key in pairs(more) do more[key] = "" end
                refresh()
            end),
        }
    end
    page = KeyValuePage:new{
        title = _("Advanced Search"), kv_pairs = rows(), value_align = "right",
        close_callback = function()
            if callbacks.on_state_change then callbacks.on_state_change(state) end
        end,
    }
    return Windows.show(owner, "advanced_search_dialog", page)
end

return SearchDialog
