-- Shared Raindrop domain rules used by transport, navigation and forms.
local _ = require("gota_gettext")
local Raindrop = {}

local function trim(value)
    return (tostring(value or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local CONTENT_TYPES = {
    -- Raindrop documents six types; "link" was missing, so selecting it
    -- silently dropped the filter and returned unfiltered results.
    link = true,
    article = true,
    image = true,
    video = true,
    audio = true,
    document = true,
}

function Raindrop.normalizedContentType(value)
    local content_type = trim(value):lower()
    if content_type == "" then return nil end
    return CONTENT_TYPES[content_type] and content_type or nil
end

local DAYS_IN_MONTH = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }

-- Raindrop documents created:YYYY-MM-DD and created:YYYY-MM (help.raindrop.io
-- filters); a well-formed but impossible date would only return nothing.
local function isCalendarDate(date)
    local year, month, day = date:match("^(%d%d%d%d)%-?(%d?%d?)%-?(%d?%d?)$")
    if not year then return false end
    month, day = tonumber(month), tonumber(day)
    if month and (month < 1 or month > 12) then return false end
    if day then
        year = tonumber(year)
        local leap = (year % 4 == 0 and year % 100 ~= 0) or year % 400 == 0
        local days = (month == 2 and leap) and 29 or DAYS_IN_MONTH[month]
        if day < 1 or day > days then return false end
    end
    return true
end

function Raindrop.normalizeDateExpression(value)
    value = trim(value)
    if value == "" then return nil end
    local operator = value:sub(1, 1)
    local date = value
    if operator == "<" or operator == ">" then
        date = value:sub(2)
    else
        operator = ""
    end
    if (date:match("^%d%d%d%d$") or
        date:match("^%d%d%d%d%-%d%d$") or
        date:match("^%d%d%d%d%-%d%d%-%d%d$")) and isCalendarDate(date) then
        return operator .. date
    end
    return nil
end

-- Translate the editor's state into the same flat fields used by the
-- request builder, counting only operators that will actually be sent.
function Raindrop.searchFilters(state)
    local filters = {}
    local count = trim(state.term) ~= "" and 1 or 0
    local more = state.more or {}
    for _index, key in ipairs({ "tag", "exclude_tag", "type", "exclude_type", "created", "last_update" }) do
        local value = trim(state[key] or more[key])
        if value ~= "" then
            if key == "type" or key == "exclude_type" then
                value = Raindrop.normalizedContentType(value)
                if not value then return nil, _("Unsupported type filter") end
            elseif key == "created" or key == "last_update" then
                value = Raindrop.normalizeDateExpression(value)
                if not value then return nil, _("Invalid date filter; use YYYY, YYYY-MM, or YYYY-MM-DD") end
            else
                value = value:gsub("^%-?#", "")
            end
            if value ~= "" then filters[key], count = value, count + 1 end
        end
    end
    for _, key in ipairs({ "important", "notag", "file", "reminder", "cache_ready" }) do
        if state.quick and state.quick[key] then filters[key], count = true, count + 1 end
    end
    if count == 0 then return nil, _("Please enter at least one search criterion") end
    if state.match == "any" and count > 1 then filters.match_or = true end
    return filters
end

function Raindrop.utf8CharacterCount(value)
    local count, index = 0, 1
    while index <= #value do
        local byte = value:byte(index)
        if byte and byte >= 0xF0 and byte <= 0xF4 then index = index + 4
        elseif byte and byte >= 0xE0 and byte <= 0xEF then index = index + 3
        elseif byte and byte >= 0xC2 and byte <= 0xDF then index = index + 2
        else index = index + 1 end
        count = count + 1
    end
    return count
end

function Raindrop.highlightReference(highlight)
    if type(highlight) ~= "table" then return nil end
    local raw = highlight.raindropRef
    local id = type(raw) == "table" and raw._id or raw
    if type(id) ~= "number" and type(id) ~= "string" then return nil end
    id = tonumber(id)
    if not id or id ~= id or id <= 0 or id >= 2 ^ 53 or id ~= math.floor(id) then
        return nil
    end
    local reference = {}
    if type(raw) == "table" then
        for key, value in pairs(raw) do reference[key] = value end
    end
    reference._id = id
    reference.title = reference.title or highlight.title
    reference.link = reference.link or highlight.link
    return reference
end

-- Raindrop's documented collection access.level: 1 public read-only,
-- 2 collaborator read-only, 3 collaborator with write access, 4 owner.
-- Returns nil when the level is unknown so the server stays the authority.
function Raindrop.canWrite(level)
    level = tonumber(level)
    if not level then return nil end
    return level >= 3
end

-- A mutation can empty the page being shown: moving the only item of the
-- last page reloads a page past the end. Returns the last page that still has
-- items, or nil when the page is fine or the total is unknown.
function Raindrop.recoverEmptyPage(data, page, perpage)
    if type(data) ~= "table" or not page or page <= 0 then return nil end
    if type(data.items) == "table" and #data.items > 0 then return nil end
    local count = tonumber(data.count)
    if not count then return nil end
    local last_page = math.max(math.ceil(count / perpage) - 1, 0)
    return last_page < page and last_page or nil
end

return Raindrop
