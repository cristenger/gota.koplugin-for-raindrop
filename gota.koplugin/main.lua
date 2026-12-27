--[[
    Gota: Raindrop.io reader for KOReader
    Read and manage your Raindrop.io bookmarks on e-ink devices.
    Version: 2.3.0
]]

local Dispatcher = require("dispatcher")
local InfoMessage = require("ui/widget/infomessage")
local Notification = require("ui/widget/notification")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local DataStorage = require("datastorage")
local logger = require("logger")
local _ = require("gota_gettext")
local unpack = unpack or table.unpack

local Settings = require("gota_settings")
local API = require("gota_api")
local ContentProcessor = require("gota_content_processor")
local GotaReader = require("gota_reader")
local UIBuilder = require("gota_ui_builder")
local Dialogs = require("gota_dialogs")
local ArticleManager = require("gota_article_manager")
local Version = require("gota_version")
local Operations = require("gota_operations")
local Raindrop = require("gota_raindrop")
local Windows = require("gota_windows")

local Gota = WidgetContainer:extend{
    name = "gota",
    is_doc_only = false,
    version = Version.version,
}

local function copyPlainTable(value)
    if type(value) ~= "table" then return value end
    local copy = {}
    for key, item in pairs(value) do copy[key] = copyPlainTable(item) end
    return copy
end

-- Collection id -> documented access.level, from the last collection
-- structure loaded in this process. Shared by the FileManager and ReaderUI
-- instances and forgotten on an account change.
local collection_access = {}

-- Trapper polls at 125 ms initially. Keep ordinary articles immediate and
-- move larger HTML conversions off the UI thread, with the same cancellation
-- and account-generation guards as their download.
local BACKGROUND_TEXT_BYTES = 256 * 1024
-- System collections are not part of API responses and belong to the user.
local OWN_SYSTEM_COLLECTIONS = { [0] = true, [-1] = true, [-99] = true }

local function searchSort(settings, term, context)
    if context and context.sort then return context.sort end
    if tostring(term or ""):find("%S") then return "score" end
    return settings:getSortOrder()
end

-- ========== INITIALIZATION ==========

function Gota:init()
    self:onDispatcherRegisterActions()
    self.settings = Settings:new()
    -- Lets KOReader's plugin manager offer "disable and delete settings".
    self.settings_file = self.settings:getSettingsPath()
    self.api = API:new(self.settings)
    self.content_processor = ContentProcessor:new()
    self.ui_builder = UIBuilder:new()
    self.dialogs = Dialogs:new(self)
    self.article_manager = ArticleManager:new(
        self.api,
        self.content_processor,
        GotaReader,
        {
            notify = function(...) self:notify(...) end,
            showProgress = function(...) self:showProgress(...) end,
            hideProgress = function(...) self:hideProgress(...) end,
        }
    )
    self.article_manager:setSettings(self.settings)
    self.widgets = {}
    self.collapsed_collection_groups = {}
    self.session_generation = self.settings.getSessionGeneration
        and self.settings:getSessionGeneration() or 0
    if self.api.setRequestExecutor then
        self.operations = Operations:new{
            get_generation = function() return self.settings:getSessionGeneration() end,
            get_progress = function() return self.widgets.progress end,
            finish = function() self:hideProgress() end,
            notify = function(text) self:notify(text, 4) end,
            invalidate = function() self.api:clearCache() end,
        }
        self.api:setRequestExecutor(function(task, context)
            return self.operations:execute(task, context)
        end)
    end
    -- Release a finished reader request before cleaning, so the cleanup
    -- below can remove its temporary document; a reload keeps both.
    GotaReader:setPluginName(self.name)
    GotaReader:onOwnerInit(self.ui and self.ui.document and self.ui.document.file)
    local removed_count, cleanup_warnings =
        self.article_manager:cleanupOrphanReaderFiles(self:readerPathsToKeep())
    if removed_count > 0 then
        logger.dbg("Gota: removed orphan reader cache files:", removed_count)
    end
    for _, warning in ipairs(cleanup_warnings) do
        logger.warn("Gota: reader cache cleanup warning:", warning)
    end
    self.ui.menu:registerToMainMenu(self)
    logger.dbg("Gota: initialized, token:", self.settings:isTokenValid() and "valid" or "missing")
end

-- ========== DISPATCHER ACTIONS ==========

function Gota:onDispatcherRegisterActions()
    Dispatcher:registerAction("gota_show_articles", {
        category = "none",
        event = "GotaShowArticles",
        title = _("Gota: all articles"),
        general = true,
    })
    Dispatcher:registerAction("gota_search", {
        category = "none",
        event = "GotaSearch",
        title = _("Gota: search articles"),
        general = true,
    })
    Dispatcher:registerAction("gota_collections", {
        category = "none",
        event = "GotaShowCollections",
        title = _("Gota: view collections"),
        general = true,
    })
end

function Gota:onGotaShowArticles()
    if not self.settings:isTokenValid() then
        self:notify(_("Please configure your Raindrop.io token first"), 3)
        return
    end
    NetworkMgr:runWhenOnline(function()
        self:showRaindrops(0, _("All articles"))
    end)
end

function Gota:onGotaSearch()
    if not self.settings:isTokenValid() then
        self:notify(_("Please configure your Raindrop.io token first"), 3)
        return
    end
    self:showSearchDialog()
end

function Gota:onGotaShowCollections()
    if not self.settings:isTokenValid() then
        self:notify(_("Please configure your Raindrop.io token first"), 3)
        return
    end
    NetworkMgr:runWhenOnline(function()
        self:showCollections()
    end)
end

-- ========== UTILITIES ==========

function Gota:notify(text, timeout)
    timeout = timeout or 3
    UIManager:show(InfoMessage:new{
        text = text,
        timeout = timeout,
    })
end

-- Non-blocking toast for confirmations (less screen disruption on e-ink)
function Gota:toast(text)
    Notification:notify(text)
end

function Gota:showProgress(text)
    if self.widgets.progress then
        UIManager:close(self.widgets.progress)
    end
    self.widgets.progress = InfoMessage:new{
        text = text,
    }
    UIManager:show(self.widgets.progress)
    UIManager:forceRePaint()
end

function Gota:hideProgress()
    if self.widgets.progress then 
        UIManager:close(self.widgets.progress) 
        self.widgets.progress = nil
    end
end

function Gota:closeWidget(name)
    if self.widgets[name] then
        local success, err = pcall(function()
            UIManager:close(self.widgets[name])
        end)
        if success then
            self.widgets[name] = nil
        else
            logger.dbg("Gota: Error cerrando widget", name, ":", err)
            self.widgets[name] = nil
        end
    end
end

function Gota:closeAllWidgets()
    for name in pairs(self.widgets) do self:closeWidget(name) end
end

function Gota:runNetworkAction(task)
    if self.operations then return self.operations:run(task) end
    return task()
end

function Gota:resetAuthenticatedNavigation(close_all)
    self.api:clearCache()
    for id in pairs(collection_access) do collection_access[id] = nil end
    if self.api.clearRateLimit then self.api:clearRateLimit() end
    self.last_advanced_search = nil
    self.collapsed_collection_groups = {}
    self.session_generation = self.settings.getSessionGeneration
        and self.settings:getSessionGeneration() or 0
    if close_all then return self:closeAllWidgets() end
    for _, name in ipairs({ "detail_viewer", "content_actions", "edit_dialog", "filter_editor",
        "filter_picker", "trash_dialog", "collections_menu", "collection_actions_menu", "raindrops_menu",
        "article_menu", "search_dialog", "search_menu", "advanced_search_dialog", "text_viewer",
        "highlights_menu", "highlight_actions_menu", "collection_picker", "saved_file_dialog" }) do
        self:closeWidget(name)
    end
end

function Gota:networkCallback(callback)
    local generation = self.settings and self.settings.getSessionGeneration
        and self.settings:getSessionGeneration() or 0
    return function(...)
        if self.settings and self.settings.getSessionGeneration and
            generation ~= self.settings:getSessionGeneration() then
            self:resetAuthenticatedNavigation()
            self:notify(_("The account changed; reopen the article before continuing"), 4)
            return
        end
        local args = { n = select("#", ...), ... }
        if self.operations then
            return self.operations:run(function() return callback(unpack(args, 1, args.n)) end)
        end
        return callback(unpack(args, 1, args.n))
    end
end

function Gota:rememberCollectionAccess(structure)
    if type(structure) ~= "table" then return end
    for _, list in ipairs({ structure.roots, structure.children }) do
        for _, collection in ipairs(type(list) == "table" and list or {}) do
            local id = type(collection) == "table" and tonumber(collection._id)
            local access = id and collection.access
            local level = type(access) == "table" and tonumber(access.level) or nil
            if id then collection_access[id] = level end
        end
    end
end

function Gota:collectionAccessLevel(collection_id)
    local id = tonumber(collection_id)
    if not id then return nil end
    if OWN_SYSTEM_COLLECTIONS[id] then return 4 end
    return collection_access[id]
end

function Gota:buildCollectionSourceContext(collection_id, collection_name, page)
    local captured_id = collection_id
    local captured_name = collection_name
    local captured_page = page or 0
    return {
        kind = "collection",
        page = captured_page,
        descriptor = { kind = "collection", collection_id = captured_id,
            collection_name = captured_name, page = captured_page },
        reload = Gota.networkCallback(self, function(focus_raindrop_id)
            self:showRaindrops(captured_id, captured_name, captured_page, focus_raindrop_id)
        end),
    }
end

function Gota:buildSearchSourceContext(term, page, filters, search_context)
    local captured_term = term
    local captured_page = page or 0
    local captured_filters = copyPlainTable(filters)
    local captured_context = copyPlainTable(search_context or {})
    return {
        kind = "search",
        page = captured_page,
        descriptor = { kind = "search", term = captured_term, page = captured_page,
            filters = copyPlainTable(captured_filters), search_context = copyPlainTable(captured_context) },
        reload = Gota.networkCallback(self, function(focus_raindrop_id)
            self:searchRaindrops(captured_term, captured_page, captured_filters,
                captured_context, focus_raindrop_id)
        end),
    }
end

function Gota:buildHighlightsSourceContext(collection_id, collection_name, page)
    local captured_id = collection_id
    local captured_name = collection_name
    local captured_page = page or 0
    return {
        kind = "highlights",
        page = captured_page,
        descriptor = { kind = "highlights", collection_id = captured_id,
            collection_name = captured_name, page = captured_page },
        reload = Gota.networkCallback(self, function(focus_raindrop_id)
            self:showHighlights(captured_id, captured_name, captured_page, focus_raindrop_id)
        end),
    }
end

-- Rebuild a SourceContext on this instance from the plain descriptor a
-- previous instance stored before handing the screen to ReaderUI.
function Gota:sourceContextFromDescriptor(descriptor)
    if type(descriptor) ~= "table" then return nil end
    if descriptor.kind == "collection" then
        return self:buildCollectionSourceContext(descriptor.collection_id,
            descriptor.collection_name, descriptor.page)
    elseif descriptor.kind == "search" then
        return self:buildSearchSourceContext(descriptor.term, descriptor.page,
            descriptor.filters, descriptor.search_context)
    elseif descriptor.kind == "highlights" then
        return self:buildHighlightsSourceContext(descriptor.collection_id,
            descriptor.collection_name, descriptor.page)
    end
    return nil
end

-- Where "Back to Gota" lands after reading this article. Data only: KOReader
-- replaces this plugin instance while the reader is open.
function Gota:readerReturnTarget(raindrop, source_context)
    return {
        view = "article",
        raindrop = raindrop,
        source = source_context and source_context.descriptor or nil,
        generation = self.settings and self.settings.getSessionGeneration
            and self.settings:getSessionGeneration() or nil,
    }
end

-- Called by GotaReader on the instance that is alive after the reader closed.
function Gota:resumeFromReader(target)
    if type(target) ~= "table" then return end
    if target.view == "offline_library" then
        self:showOfflineLibrary()
        return
    end
    if target.view ~= "article" or type(target.raindrop) ~= "table" then return end
    local generation = self.settings and self.settings.getSessionGeneration
        and self.settings:getSessionGeneration() or nil
    if target.generation ~= nil and target.generation ~= generation then
        self:notify(_("The account changed; reopen the article before continuing"), 4)
        return
    end
    Gota.networkCallback(self, function()
        self:showRaindropContent(target.raindrop, self:sourceContextFromDescriptor(target.source))
    end)()
end

function Gota:handleSavedFile(filename, options)
    if type(filename) ~= "string" or filename == "" then return false end
    self:showSavedFileActions(filename, options)
    return true
end

--[[
    options.on_return rebuilds the screen the save came from. It runs both when
    the user stays in Gota and when they come back from reading, so the article
    menu recomputes its offline state and starts offering "Continue reading".

    options.normalize_styles says whether the saved file carries third-party
    publisher CSS. Gota's own annotated exports ship a tuned stylesheet that the
    normalization policy would flatten, so they opt out.
]]
function Gota:showSavedFileActions(filename, options)
    local ButtonDialog = require("ui/widget/buttondialog")
    options = options or {}
    local display_name, truncated = UIBuilder.truncateUTF8ByCharacters(filename:match("([^/]+)$") or filename, 96)
    if truncated then display_name = display_name .. "…" end
    local directory = filename:match("^(.*)/[^/]+$")
    local function refresh()
        if type(options.on_return) == "function" then options.on_return() end
    end
    self:closeWidget("saved_file_dialog")
    local dialog = ButtonDialog:new{
        title = _("Saved: ") .. display_name,
        title_align = "center",
        buttons = {{
            {
                text = _("Read now"),
                callback = function()
                    self:closeWidget("saved_file_dialog")
                    -- Teardown is deferred to before_open_callback: GotaReader
                    -- runs it only after the file and provider checks pass, so
                    -- a failed open leaves Gota's navigation intact.
                    self.article_manager:openSavedFile(filename, {
                        normalize_styles = options.normalize_styles == true,
                        before_open_callback = function() self:closeAllWidgets() end,
                        return_target = options.return_target,
                    })
                end,
            },
        }, {
            {
                text = _("Stay in Gota"),
                callback = function()
                    self:closeWidget("saved_file_dialog")
                    refresh()
                end,
            },
            {
                text = _("Open folder"),
                enabled = directory ~= nil,
                select_enabled = directory ~= nil,
                callback = function()
                    if not directory then return end
                    self:closeAllWidgets()
                    UIManager:nextTick(function() GotaReader:showFolder(filename) end)
                end,
            },
        }},
    }
    Windows.show(self, "saved_file_dialog", dialog)
end

-- ========== MAIN MENU ==========

function Gota:getSubMenuItems()
    local token_valid = function()
        return self.settings and self.settings:isTokenValid()
    end

    local configuration_items = {
        {
            text = _("Configure access token"),
            callback = function() self:showTokenDialog() end,
        },
        {
            text = _("Configure export folder"),
            callback = function() self:showDownloadPathDialog() end,
        },
        {
            text_func = function()
                return self.settings:isTLSVerificationEnabled()
                    and _("Server verification: enabled") or _("Server verification: disabled")
            end,
            callback = function() self:showTransportSecurityPicker() end,
        },
        {
            text_func = function()
                local sort_labels = {
                    ["-created"] = _("newest first"),
                    ["created"]  = _("oldest first"),
                    ["title"]    = _("title A-Z"),
                    ["-title"]   = _("title Z-A"),
                    ["-sort"]    = _("custom order"),
                    ["domain"]   = _("domain A-Z"),
                    ["-domain"]  = _("domain Z-A"),
                }
                local label = sort_labels[self.settings:getSortOrder()] or _("newest first")
                return _("Sort order") .. ": " .. label
            end,
            callback = function() self:showSortPicker() end,
        },
        {
            text_func = function()
                return string.format(_("Content limits: %d MiB text / %d MiB reader file"),
                    self.settings:getMaxCacheMemoryBytes() / 1048576,
                    self.settings:getMaxCacheFileBytes() / 1048576)
            end,
            callback = function() self:showCacheLimitPicker() end,
        },
        {
            text = _("Debug Raindrop API connection"),
            callback = function() self:showDebugInfo() end,
        },
    }
    if token_valid() then
        table.insert(configuration_items, 2, {
            text = _("Remove access token"),
            callback = function() self:confirmRemoveToken() end,
        })
    end

    local items = {
        {
            text = _("Saved on this device"),
            callback = function() self:showOfflineLibrary() end,
        },
        {
            text = _("All articles"),
            enabled_func = token_valid,
            callback = function()
                NetworkMgr:runWhenOnline(function()
                    self:showRaindrops(0, _("All articles"))
                end)
            end,
        },
        {
            text = _("View collections"),
            enabled_func = token_valid,
            callback = function()
                NetworkMgr:runWhenOnline(function()
                    self:showCollections()
                end)
            end,
        },
        {
            text = _("Search articles"),
            enabled_func = token_valid,
            callback = function() self:showSearchDialog() end,
        },
        {
            text = _("Advanced search"),
            enabled_func = token_valid,
            callback = function()
                NetworkMgr:runWhenOnline(function()
                    self:showAdvancedSearchDialog()
                end)
            end,
        },
        {
            text = _("All highlights"),
            enabled_func = token_valid,
            callback = function()
                NetworkMgr:runWhenOnline(function() self:showHighlights(nil, _("All highlights"), 0) end)
            end,
        },
        {
            text = _("Configuration"),
            sub_item_table = configuration_items,
        },
    }

    if GotaReader:canReturn() then
        table.insert(items, 1, {
            text = _("< Back to Gota"),
            callback = function()
                GotaReader:onReturn()
            end,
        })
    end

    return items
end

function Gota:addToMainMenu(menu_items)
    menu_items.gota = {
        text = _("Gota"),
        sub_item_table_func = function()
            return self:getSubMenuItems()
        end,
    }
end

-- ReaderUI emits PreRenderDocument after loading the document and before the
-- first render, which is the only point where a stylesheet can be installed
-- without paying for a second render. The path guard keeps this inert for
-- books opened outside Gota, for the outgoing document during switchDocument,
-- and for temporary HTML reopened from history without an active request.
function Gota:onPreRenderDocument()
    local path = self.ui and self.ui.document and self.ui.document.file
    if not GotaReader:shouldNormalize(path) then return end

    -- Presentation only: a failure must never keep the article from opening,
    -- and the warning carries no article title, URL or content.
    local applied, apply_error = GotaReader:applyStyleNormalization(self.ui)
    if not applied then
        logger.warn("Gota: full-reader style normalization was not applied:",
            tostring(apply_error))
    else
        logger.dbg("Gota: full-reader styles normalized:", path)
    end
end

-- Reader documents the orphan cleanup must keep for this owner: its own
-- document plus the pending Gota request and anything still open in ReaderUI.
-- Temporary articles are deliberately not removed on CloseDocument: a native
-- reload emits it and then reopens the same path (see GotaReader:onOwnerInit).
function Gota:readerPathsToKeep()
    local keep = {}
    local active_path = self.ui and self.ui.document and self.ui.document.file
    if type(active_path) == "string" then keep[1] = active_path end
    for _, path in ipairs(GotaReader:getProtectedPaths()) do keep[#keep + 1] = path end
    return keep
end

-- ========== DIALOGS ==========

function Gota:showTokenDialog()
    self.dialogs:showTokenDialog(
        self.settings:getToken(),
        {
            test = function(token) self:testToken(token) end,
            save = function(token)
                local previous_token = self.settings:getToken()
                self.settings:setToken(token)
                local saved, save_error = self.settings:save()
                if not saved then self.settings:setToken(previous_token)
                elseif previous_token ~= token then self:resetAuthenticatedNavigation() end
                return saved, save_error
            end,
            notify = function(...) self:notify(...) end,
        }
    )
end

function Gota:showTransportSecurityPicker()
    local ConfirmBox = require("ui/widget/confirmbox")
    local enabled = self.settings:isTLSVerificationEnabled()
    local function save(value)
        self.settings:setTLSVerificationEnabled(value)
        local saved, err = self.settings:save()
        if not saved then
            self.settings:setTLSVerificationEnabled(enabled)
            self:notify(_("Error saving configuration: ") .. tostring(err), 4)
            return
        end
        self.api:clearCache()
        self:toast(value and _("Server verification enabled") or _("Server verification disabled"))
    end
    if not enabled then save(true); return end
    Windows.show(self, "tls_dialog", ConfirmBox:new{
        text = _("Disable server verification?\n\nUse this only for device compatibility. The connection will be encrypted, but an attacker could impersonate Raindrop and obtain your token."),
        ok_text = _("Disable verification"),
        ok_callback = function() save(false) end,
    })
end

function Gota:showOfflineLibrary()
    local copies, err = self.article_manager:listOfflineCopies()
    if not copies then
        self:notify(_("Could not read saved articles: ") .. tostring(err), 4)
        return
    end
    local items = {}
    for copy_index, copy in ipairs(copies) do
        local saved = copy
        local detail = saved.annotated and _("Notes and highlights") or _("Original copy")
        if saved.percent then detail = detail .. string.format(" · %d%%", saved.percent) end
        items[#items + 1] = {
            text = saved.title .. " — " .. detail,
            callback = function()
                self.article_manager:openSavedFile(saved.path, {
                    normalize_styles = not saved.annotated,
                    before_open_callback = function() self:closeAllWidgets() end,
                    return_target = { view = "offline_library" },
                })
            end,
        }
    end
    if #items == 0 then
        items[1] = { text = _("No saved articles on this device"), enabled = false, select_enabled = false }
    end
    items[#items + 1] = { text = _("Reload"), callback = function() self:showOfflineLibrary() end }
    self:closeWidget("offline_menu")
    local menu = self.ui_builder:createMenu(_("Saved on this device"), items, {
        items_max_lines = 2, multilines_forced = true,
    })
    Windows.show(self, "offline_menu", menu)
end

function Gota:confirmRemoveToken()
    self.dialogs:confirmRemoveToken(Gota.networkCallback(self, function()
        local removed, remove_error = self.settings:clearToken()
        if not removed then
            self:notify(_("Could not remove the local access token: ") ..
                (remove_error or _("Unknown error")), 4)
            return
        end
        Gota.resetAuthenticatedNavigation(self, true)
        self:notify(remove_error or _("Local access token removed"), remove_error and 8 or 3)
    end))
end

function Gota:showSearchDialog(context)
    self.dialogs:showSearchDialog(
        Gota.networkCallback(self, function(term) self:searchRaindrops(term, 0, nil, context) end),
        function(msg) if msg then self:notify(msg) end end
    )
end

function Gota:showAdvancedSearchDialog(context)
    context = context or {}
    self:showProgress(_("Loading filters..."))
    local filters_data, filters_err = self.api:getFilters(context.collection_id or 0, nil, nil,
        { tags_sort = "-count" })
    self:hideProgress()

    if not filters_data then
        self:notify(_("Error loading filters: ") .. (filters_err or _("Unknown error")), 4)
        return
    end

    local initial_state = copyPlainTable(self.last_advanced_search or {
        term = "", tag = "", type = "", quick = {}, match = "all", more = {},
    })
    self.dialogs:showAdvancedSearchDialog(
        filters_data,
        initial_state,
        {
            build_summary = function(state)
                return self.ui_builder.buildActiveFilterSummary(
                    state, context, searchSort(self.settings, state.term, context))
            end,
            on_state_change = Gota.networkCallback(self, function(state)
                self.last_advanced_search = copyPlainTable(state)
            end),
            on_search = Gota.networkCallback(self, function(state, filters)
                self.last_advanced_search = copyPlainTable(state)
                local search_context = copyPlainTable(context)
                search_context.filter_summary = self.ui_builder.buildActiveFilterSummary(
                    state, context, searchSort(self.settings, state.term, context))
                self:searchRaindrops(state.term, 0, filters, search_context)
            end),
            notify = function(...) self:notify(...) end,
        }
    )
end

function Gota:showCacheLimitPicker()
    local ButtonDialog = require("ui/widget/buttondialog")
    local dialog
    local function presetButton(kind, mib)
        local current = kind == "memory" and self.settings:getMaxCacheMemoryBytes()
            or self.settings:getMaxCacheFileBytes()
        return {
            text = string.format("%s: %d MiB", kind == "memory" and _("Text") or _("Reader"), mib),
            checked_func = function() return current == mib * 1048576 end,
            no_refresh_checkmark = true,
            callback = function()
                local setter = kind == "memory" and self.settings.setMaxCacheMemoryBytes
                    or self.settings.setMaxCacheFileBytes
                setter(self.settings, mib * 1048576)
                local saved, save_error = self.settings:save()
                if not saved then
                    setter(self.settings, current)
                    self:notify(_("Error saving configuration: ") .. tostring(save_error), 4)
                end
                UIManager:close(dialog)
                self:showCacheLimitPicker()
            end,
        }
    end
    dialog = ButtonDialog:new{
        title = _("Content size limits") .. "\n" ..
            _("Text uses the smaller RAM limit; direct reader downloads use the larger file limit."),
        buttons = {
            { presetButton("memory", 2), presetButton("memory", 4) },
            { presetButton("memory", 8), presetButton("memory", 16) },
            { presetButton("memory", 32), presetButton("memory", 64) },
            { presetButton("file", 16), presetButton("file", 32) },
            { presetButton("file", 64), presetButton("file", 128) },
            { presetButton("file", 256), presetButton("file", 512) },
            {{ text = _("Close"), id = "close", callback = function() UIManager:close(dialog) end }},
        },
    }
    Windows.show(self, "cache_limits", dialog)
end

function Gota:showDebugInfo()
    self.dialogs:showDebugInfo(
        self.settings:getDebugInfo(),
        self.api.server_url,
        self.api:getTransportSecurityInfo()
    )
end

function Gota:showDownloadPathDialog()
    self.dialogs:showDownloadPathDialog(
        self.settings:getDownloadPath(),
        {
            save = function(new_path)
                local previous_path = self.settings:getDownloadPath()
                local stored_path, validation_error = self.settings:setDownloadPath(new_path)
                if not stored_path then return false, validation_error end
                local success, save_error = self.settings:save()
                if not success then self.settings:setDownloadPath(previous_path) end
                return success, save_error, stored_path
            end,
            validate = function(path) return self.settings:validateDownloadPath(path) end,
            notify = function(...) self:notify(...) end,
            get_data_dir = function() return DataStorage:getDataDir() end,
        }
    )
end

-- ========== COLLECTIONS ==========

function Gota:showCollections()
    self:showProgress(_("Loading collections..."))
    local structure, err = self.api:getCollectionStructure()
    Gota.rememberCollectionAccess(self, structure)
    local stats = structure and self.api:getUserStats() or nil
    self:hideProgress()

    if not structure then
        self:notify(_("Error retrieving collections:") .. "\n" .. (err or _("Unknown error")), 4)
        return
    end

    self:renderCollections(structure, stats)
end

function Gota:renderCollections(structure, stats)
    local items, stats_by_id = {}, {}
    for _, item in ipairs(stats and stats.items or {}) do
        if item._id ~= nil then stats_by_id[tostring(item._id)] = tonumber(item.count) end
    end
    local function systemText(label, id)
        local count = stats_by_id[tostring(id)]
        return count and string.format("%s (%d)", label, count) or label
    end

    table.insert(items, {
        text = systemText(_("All articles"), 0),
        callback = Gota.networkCallback(self, function() self:showRaindrops(0, _("All articles")) end),
    })
    table.insert(items, {
        text = systemText(_("Unsorted (inbox)"), -1),
        callback = Gota.networkCallback(self, function() self:showRaindrops(-1, _("Unsorted")) end),
    })

    -- User collections
    local collection_items = self.ui_builder:buildCollectionItems(
        structure,
        Gota.networkCallback(self, function(id, title) self:showCollectionActions(id, title) end),
        {
            collapsed_groups = self.collapsed_collection_groups,
            on_toggle_group = Gota.networkCallback(self, function(key, collapsed)
                self.collapsed_collection_groups[key] = collapsed
                self:renderCollections(structure, stats)
            end),
        }
    )
    for _, item in ipairs(collection_items) do
        table.insert(items, item)
    end

    local meta = stats and stats.meta or nil
    for _, statistic in ipairs({
        { key = "broken", label = _("Broken links") },
        { key = "duplicates", label = _("Duplicate links") },
    }) do
        local raw_value = meta and meta[statistic.key] or nil
        local value = type(raw_value) == "table" and tonumber(raw_value.count)
            or tonumber(raw_value)
        if value then
            items[#items + 1] = {
                text = string.format("%s: %d", statistic.label, value),
                enabled = false,
                select_enabled = false,
            }
        end
    end

    -- Trash at the bottom
    table.insert(items, {
        text = systemText(_("Trash"), -99),
        callback = Gota.networkCallback(self, function() self:showRaindrops(-99, _("Trash")) end),
    })

    -- Reload option
    table.insert(items, {
        text = _("Reload collections"),
        callback = Gota.networkCallback(self, function()
            self:closeWidget("collections_menu")
            self.api:clearCacheFor("/collections")
            self.api:clearCacheFor("/user")
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:showCollections()
            end))
        end),
    })

    self:closeWidget("collections_menu")
    local menu = self.ui_builder:createMenu(_("Raindrop Collections"), items, { items_max_lines = 2 })
    Windows.show(self, "collections_menu", menu)
    if structure.warnings and #structure.warnings > 0 and not structure._warnings_shown then
        structure._warnings_shown = true
        self:notify(_("Some collection information could not be loaded."), 4)
    end
end

function Gota:showCollectionActions(collection_id, collection_name)
    local items = {
        { text = _("View articles"), callback = Gota.networkCallback(self, function()
            self:showRaindrops(collection_id, collection_name)
        end) },
        { text = _("Search this collection"), callback = Gota.networkCallback(self, function()
            self:showSearchDialog({ collection_id = collection_id, collection_name = collection_name })
        end) },
        { text = _("Search this collection and subcollections"), callback = Gota.networkCallback(self, function()
            self:showSearchDialog({ collection_id = collection_id, collection_name = collection_name, nested = true })
        end) },
        { text = _("Advanced search"), callback = Gota.networkCallback(self, function()
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:showAdvancedSearchDialog({ collection_id = collection_id, collection_name = collection_name })
            end))
        end) },
        { text = _("Highlights in this collection"), callback = Gota.networkCallback(self, function()
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:showHighlights(collection_id, collection_name, 0)
            end))
        end) },
    }
    self:closeWidget("collection_actions_menu")
    local menu = self.ui_builder:createMenu(collection_name, items)
    Windows.show(self, "collection_actions_menu", menu)
end

-- ========== RAINDROPS (ARTICLES) ==========

function Gota:formatRaindropQuickInfo(raindrop)
    local info = (raindrop.title or _("Untitled")) .. "\n\n"
    info = info .. (raindrop.domain or "") .. "\n"
    info = info .. (_("Type") .. ": " .. (raindrop.type or "link")) .. "\n"
    if raindrop.tags and #raindrop.tags > 0 then
        info = info .. (_("Tags") .. ": " .. table.concat(raindrop.tags, ", ")) .. "\n"
    end
    if raindrop.broken then info = info .. _("Broken link") .. "\n" end
    if raindrop.important then info = info .. _("Favorite") .. "\n" end
    if raindrop.reminder and raindrop.reminder.data then
        info = info .. (_("Reminder") .. ": " .. tostring(raindrop.reminder.data)) .. "\n"
    end
    if raindrop.file and raindrop.file.name then
        info = info .. (_("File") .. ": " .. tostring(raindrop.file.name)) .. "\n"
    end
    if raindrop.note and raindrop.note ~= "" then info = info .. _("Note") .. "\n" end
    if type(raindrop.highlights) == "table" and #raindrop.highlights > 0 then
        info = info .. string.format(_("Highlights: %d"), #raindrop.highlights) .. "\n"
    end
    if raindrop.cache then
        info = info .. (_("Web copy") .. ": " .. (raindrop.cache.status or "unknown"))
    end
    return info
end

function Gota:showRaindrops(collection_id, collection_name, page, focus_raindrop_id)
    page = page or 0
    local perpage = 25
    local sort = self.settings:getSortOrder()

    self:showProgress(_("Loading articles..."))
    local raindrops, err = self.api:getRaindrops(collection_id, page, perpage, sort)
    self:hideProgress()

    if not raindrops then
        self:notify(_("Error retrieving articles: ") .. (err or _("Unknown error")), 4)
        return
    end
    local recovered_page = Raindrop.recoverEmptyPage(raindrops, page, perpage)
    if recovered_page then
        return self:showRaindrops(collection_id, collection_name, recovered_page, focus_raindrop_id)
    end

    local source_context = self:buildCollectionSourceContext(collection_id, collection_name, page)
    local items = self.ui_builder:buildRaindropItems(
        raindrops,
        Gota.networkCallback(self, function(raindrop) self:showRaindropContent(raindrop, source_context) end),
        -- Hold callback: quick info popup (no API calls, data already in list item)
        Gota.networkCallback(self, function(raindrop)
            self.dialogs:showArticleInfo(raindrop, self:formatRaindropQuickInfo(raindrop))
        end)
    )

    -- Pagination
    local subtitle = self.ui_builder:addPagination(
        items,
        raindrops,
        page,
        perpage,
        Gota.networkCallback(self, function(new_page)
            self:showRaindrops(collection_id, collection_name, new_page)
        end)
    )

    -- Reload option at the bottom
    table.insert(items, {
        text = _("Reload"),
        callback = Gota.networkCallback(self, function()
            self:closeWidget("raindrops_menu")
            self.api:clearCacheFor("/raindrops/" .. tostring(collection_id))
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:showRaindrops(collection_id, collection_name, page)
            end))
        end),
    })

    self:closeWidget("raindrops_menu")
    local menu_title = collection_name or _("Articles")
    if raindrops.count ~= nil then menu_title = string.format("%s (%d)", menu_title, raindrops.count) end
    local menu = self.ui_builder:createMenu(menu_title, items, {
        subtitle = subtitle,
        focus_raindrop_id = focus_raindrop_id,
        items_max_lines = 2,
        multilines_forced = true,
    })
    Windows.show(self, "raindrops_menu", menu)
end

-- ========== SORT PICKER ==========

function Gota:showSortPicker()
    local ButtonDialog = require("ui/widget/buttondialog")
    local current = self.settings:getSortOrder()

    local function makeSortButton(label, value)
        return {
            text = label,
            checked_func = function() return value == current end,
            no_refresh_checkmark = true,
            callback = function()
                self:closeWidget("sort_dialog")
                self.settings:setSortOrder(value)
                local saved, save_error = self.settings:save()
                if not saved then
                    self.settings:setSortOrder(current)
                    self:notify(_("Error saving configuration: ") .. tostring(save_error), 4)
                    return
                end
                self:toast(_("Sort order: ") .. label)
            end,
        }
    end

    local dialog = ButtonDialog:new{
        title = _("Sort articles by"),
        title_align = "center",
        buttons = {
            { makeSortButton(_("Newest first"), "-created") },
            { makeSortButton(_("Oldest first"), "created") },
            { makeSortButton(_("Title A-Z"), "title") },
            { makeSortButton(_("Title Z-A"), "-title") },
            { makeSortButton(_("Domain A-Z"), "domain") },
            { makeSortButton(_("Domain Z-A"), "-domain") },
            { makeSortButton(_("Custom order"), "-sort") },
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        self:closeWidget("sort_dialog")
                    end,
                },
            },
        },
    }
    Windows.show(self, "sort_dialog", dialog)
end

-- ========== ARTICLE CONTENT ==========

function Gota:showRaindropContent(raindrop, source_context)
    if not raindrop then
        self:notify(_("Error loading article: ") .. _("Unknown error"), 4)
        return
    end

    -- Cargar datos completos
    local err
    raindrop, err = self.article_manager:loadFullArticle(raindrop)

    if not raindrop then
        self:notify(_("Error loading article: ") .. (err or _("Unknown error")), 4)
        return
    end
    
    local cache_available = raindrop.cache and raindrop.cache.status == "ready"
    
    -- Construir menú con callbacks
    local current_collection_id = raindrop.collection and raindrop.collection["$id"]
    local in_trash = tonumber(current_collection_id) == -99
    local offline_state = self.article_manager:getOfflineState(raindrop)
    local return_to_article = Gota.networkCallback(self, function()
        self:showRaindropContent(raindrop, source_context)
    end)
    local reader_return = Gota.readerReturnTarget(self, raindrop, source_context)
    local article_callbacks = {
        continue_reading = function()
            -- Deliberately independent of cache_available: the copy is on disk.
            self.article_manager:openOfflineCopy(
                raindrop,
                function() self:closeAllWidgets() end,
                reader_return
            )
        end,
        open_reader = function()
            if cache_available then
                self.article_manager:openInReader(
                    raindrop,
                    function() self:closeAllWidgets() end,
                    reader_return
                )
            else
                self:notify(_("Content is not available yet"))
            end
        end,
        show_text = function()
            local loaded, load_error = self.article_manager:loadCacheContent(
                raindrop, { retry = true })
            if self.article_manager:hasValidCache(loaded) then
                self:showRaindropCachedContent(loaded, source_context)
            else
                local message = _("Could not load web copy text: ") ..
                    (load_error or _("unknown error"))
                local cache_size = loaded and loaded.cache and tonumber(loaded.cache.size)
                local reader_limit = self.settings:getMaxCacheFileBytes()
                local text_limit = self.settings:getMaxCacheMemoryBytes()
                if cache_size and cache_size > text_limit and cache_size <= reader_limit then
                    message = message .. "\n" ..
                        _("Try Open in full reader or increase the text limit.")
                end
                self:notify(message)
            end
        end,
        show_info = function()
            self:showRaindropInfo(raindrop)
        end,
        show_notes = function()
            self:showRaindropNotes(raindrop)
        end,
        show_highlights = function()
            self:showRaindropHighlights(raindrop)
        end,
        save_html = function()
            self:handleSavedFile(self.article_manager:downloadHTML(raindrop), {
                normalize_styles = true,
                on_return = return_to_article,
                return_target = reader_return,
            })
        end,
        save_html_with_notes = function()
            self:handleSavedFile(self.article_manager:downloadHTMLWithNotes(raindrop), {
                -- Gota authors this document; its own stylesheet must survive.
                normalize_styles = false,
                on_return = return_to_article,
                return_target = reader_return,
            })
        end,
        show_link = function()
            self.dialogs:showLinkInfo(raindrop)
        end,
        reload = function()
            self.article_manager:reloadArticle(
                raindrop._id,
                function(rd) self:showRaindropContent(rd, source_context) end
            )
        end,
        in_trash = in_trash,
        toggle_favorite = function()
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:updateCurrentRaindrop(raindrop, { important = not raindrop.important },
                    _("Favorite updated"), nil, source_context)
            end))
        end,
        edit_note = function() self:editRaindropNote(raindrop, source_context) end,
        edit_tags = function() self:editRaindropTags(raindrop, source_context) end,
        move_collection = function() self:chooseRaindropCollection(raindrop, source_context) end,
        move_to_trash = function()
            self:confirmTrashRaindrop(raindrop, current_collection_id, source_context)
        end,
    }
    -- Raindrop rejects edits in shared read-only collections; do not offer
    -- them. An unknown level keeps the actions and the server decides.
    if Raindrop.canWrite(Gota.collectionAccessLevel(self, current_collection_id)) == false then
        for _, name in ipairs({ "toggle_favorite", "edit_note", "edit_tags",
            "move_collection", "move_to_trash" }) do
            article_callbacks[name] = nil
        end
        article_callbacks.read_only = true
    end
    if self.operations then
        for name, callback in pairs(article_callbacks) do
            if type(callback) == "function" then
                article_callbacks[name] = self:networkCallback(callback)
            end
        end
    end
    local items = self.ui_builder:buildArticleMenu(raindrop, cache_available, article_callbacks, offline_state)

    self:closeWidget("article_menu")
    local menu = self.ui_builder:createMenu(
        raindrop.title or _("Article"),
        items
    )
    Windows.show(self, "article_menu", menu)
end

function Gota:showRaindropInfo(raindrop)
    local content = self.content_processor:formatArticleInfo(raindrop)
    self.dialogs:showArticleInfo(raindrop, content)
end

function Gota:showRaindropNotes(raindrop)
    local content = self.content_processor:formatNotes(raindrop)
    self.dialogs:showArticleInfo(raindrop, content, _("View notes"), "bookmark")
end

function Gota:showRaindropHighlights(raindrop)
    local content = self.content_processor:formatHighlights(raindrop)
    self.dialogs:showArticleInfo(raindrop, content, _("Highlights"), "bookmark")
end

function Gota:showRaindropCachedContent(raindrop, source_context)
    if not raindrop.cache or not raindrop.cache.text then
        self:notify(_("No web copy text is loaded"))
        return
    end
    
    local function convert() return self.content_processor:formatArticleText(raindrop) end
    local formatted_content
    if self.operations and #raindrop.cache.text >= BACKGROUND_TEXT_BYTES then
        self:showProgress(_("Preparing article..."))
        formatted_content = self.operations:execute(convert, { text_only = true })
        self:hideProgress()
    else
        formatted_content = convert()
    end
    if not formatted_content then
        self:notify(_("No readable text found. Try opening the full reader."), 4)
        return
    end

    -- The text viewer sits above the article screen, so it has to be dismissed
    -- before rebuilding it; otherwise the menu stacks on top of the still-open
    -- web-copy text.
    local return_to_article = Gota.networkCallback(self, function()
        self:closeWidget("text_viewer")
        self:showRaindropContent(raindrop, source_context)
    end)
    local reader_return = Gota.readerReturnTarget(self, raindrop, source_context)

    local viewer_callbacks = {
        open_reader = function()
            self.article_manager:openInReader(
                raindrop,
                function() self:closeAllWidgets() end,
                reader_return
            )
        end,
        show_link = function() self.dialogs:showLinkInfo(raindrop) end,
        save_html = function()
            self:handleSavedFile(self.article_manager:downloadHTML(raindrop), {
                normalize_styles = true,
                on_return = return_to_article,
                return_target = reader_return,
            })
        end,
        save_html_with_notes = function()
            self:handleSavedFile(self.article_manager:downloadHTMLWithNotes(raindrop), {
                normalize_styles = false,
                on_return = return_to_article,
                return_target = reader_return,
            })
        end,
    }
    if self.operations then
        for name, callback in pairs(viewer_callbacks) do
            viewer_callbacks[name] = self:networkCallback(callback)
        end
    end
    viewer_callbacks.actions = Gota.networkCallback(self, function()
        self.dialogs:showContentActions(raindrop, viewer_callbacks)
    end)
    local buttons = self.ui_builder:buildContentViewerButtons(viewer_callbacks)
    
    self.dialogs:showContentViewer(
        _("Web copy text"),
        formatted_content,
        buttons
    )
end

-- ========== SEARCH ==========

function Gota:searchRaindrops(search_term, page, filters, context, focus_raindrop_id)
    page = page or 0
    local perpage = 25
    context = copyPlainTable(context or {})
    local effective_sort = searchSort(self.settings, search_term, context)
    context.sort = effective_sort
    
    self:showProgress(_("Searching articles..."))
    local results, err = self.api:searchRaindrops(search_term, page, perpage, filters, nil, {
        collection_id = context.collection_id or 0,
        nested = context.nested == true,
        sort = effective_sort,
    })
    self:hideProgress()
    
    if not results then
        self:notify(_("Search error: ") .. (err or _("Unknown error")), 4)
        return
    end
    local recovered_page = Raindrop.recoverEmptyPage(results, page, perpage)
    if recovered_page then
        return self:searchRaindrops(search_term, recovered_page, filters, context, focus_raindrop_id)
    end
    
    local source_context = self:buildSearchSourceContext(search_term, page, filters, context)
    local items = self.ui_builder:buildRaindropItems(
        results,
        Gota.networkCallback(self, function(raindrop) self:showRaindropContent(raindrop, source_context) end),
        -- Hold callback: quick info (same as showRaindrops)
        Gota.networkCallback(self, function(raindrop)
            self.dialogs:showArticleInfo(raindrop, self:formatRaindropQuickInfo(raindrop))
        end)
    )
    
    -- Añadir paginación simple
    local subtitle = self.ui_builder:addPagination(
        items,
        results,
        page,
        perpage,
        Gota.networkCallback(self, function(new_page)
            self:searchRaindrops(search_term, new_page, filters, context)
        end)
    )
    
    local filter_summary
    do
        filters = filters or {}
        filter_summary = self.ui_builder.buildActiveFilterSummary({
            term = search_term,
            tag = filters.tag,
            type = filters.type,
            match = filters.match_or and "any" or "all",
            quick = {
                important = filters.important,
                notag = filters.notag,
                file = filters.file,
                reminder = filters.reminder,
                cache_ready = filters.cache_ready,
            },
            more = {
                exclude_tag = filters.exclude_tag,
                exclude_type = filters.exclude_type,
                created = filters.created,
                last_update = filters.last_update,
            },
        }, context, effective_sort)
    end
    -- The title bar subtitle is a single line. Keep the full expression
    -- accessible even when tags or the search term need several lines.
    table.insert(items, 1, {
        text = _("Search criteria"),
        callback = Gota.networkCallback(self, function()
            self.dialogs:showText(_("Search criteria"), filter_summary)
        end),
    })
    subtitle = subtitle .. " · " .. filter_summary
    
    self:closeWidget("search_menu")
    local menu = self.ui_builder:createMenu(
        _("Search results"),
        items,
        {
            subtitle = subtitle,
            focus_raindrop_id = focus_raindrop_id,
            items_max_lines = 2,
            multilines_forced = true,
        }
    )
    Windows.show(self, "search_menu", menu)
end

-- ========== GLOBAL HIGHLIGHTS ==========

function Gota:showHighlights(collection_id, collection_name, page, focus_raindrop_id)
    page = page or 0
    local perpage = 25
    self:showProgress(_("Loading highlights..."))
    local response, err = self.api:getHighlights(collection_id, page, perpage)
    self:hideProgress()
    if not response then
        self:notify(_("Error loading highlights: ") .. (err or _("Unknown error")), 4)
        return
    end
    local recovered_page = Raindrop.recoverEmptyPage(response, page, perpage)
    if recovered_page then
        return self:showHighlights(collection_id, collection_name, recovered_page, focus_raindrop_id)
    end
    local source_context = self:buildHighlightsSourceContext(collection_id, collection_name, page)
    local items = self.ui_builder:buildHighlightItems(response, Gota.networkCallback(self, function(highlight)
        self:showHighlightActions(highlight, source_context)
    end))
    local subtitle = self.ui_builder:addPagination(items, response, page, perpage, Gota.networkCallback(self, function(new_page)
        self:showHighlights(collection_id, collection_name, new_page)
    end), "highlights")
    self:closeWidget("highlights_menu")
    local menu = self.ui_builder:createMenu(
        collection_id and (_("Highlights") .. " — " .. tostring(collection_name)) or _("All highlights"),
        items,
        {
            subtitle = subtitle,
            focus_raindrop_id = focus_raindrop_id,
            items_max_lines = 2,
            multilines_forced = true,
        })
    Windows.show(self, "highlights_menu", menu)
end

function Gota:showHighlightActions(highlight, source_context)
    local reference = Raindrop.highlightReference(highlight)
    local items = {{
        text = _("View highlight details"),
        callback = Gota.networkCallback(self, function()
            self.dialogs:showArticleInfo({ title = highlight.title or _("Highlight") },
                self.content_processor:formatHighlightInfo(highlight), _("Highlight"), "bookmark")
        end),
    }}
    if reference and reference._id then
        items[#items + 1] = {
            text = _("Open related article"),
            callback = Gota.networkCallback(self, function() self:showRaindropContent(reference, source_context) end),
        }
    end
    self:closeWidget("highlight_actions_menu")
    local menu = self.ui_builder:createMenu(
        highlight.title or _("Highlight"), items)
    Windows.show(self, "highlight_actions_menu", menu)
end

-- ========== REVERSIBLE BOOKMARK EDITING ==========

function Gota:updateCurrentRaindrop(raindrop, patch, success_message, dialog_to_close, source_context)
    self:showProgress(_("Updating bookmark..."))
    local response, err = self.api:updateRaindrop(raindrop._id, patch)
    self:hideProgress()
    if not response then
        self:notify(_("Could not update bookmark: ") .. (err or _("Unknown error")), 4)
        return false
    end
    local updated = self.article_manager:adoptFullArticle(response.item)
    if dialog_to_close then UIManager:close(dialog_to_close) end
    self:closeWidget("article_menu")
    self:toast(success_message or _("Bookmark updated"))
    if source_context and type(source_context.reload) == "function" then
        source_context.reload(updated._id)
    else
        self:showRaindropContent(updated, { kind = "standalone", page = 0 })
    end
    return true
end

function Gota:editRaindropNote(raindrop, source_context)
    self.dialogs:showEditNoteDialog(raindrop.note, {
        notify = function(...) self:notify(...) end,
        save = Gota.networkCallback(self, function(note, dialog)
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:updateCurrentRaindrop(raindrop, { note = note }, _("Note updated"),
                    dialog, source_context)
            end))
        end),
    })
end

function Gota:editRaindropTags(raindrop, source_context)
    self.dialogs:showEditTagsDialog(raindrop.tags, {
        save = Gota.networkCallback(self, function(tags, dialog)
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                self:updateCurrentRaindrop(raindrop, { tags = tags }, _("Tags updated"),
                    dialog, source_context)
            end))
        end),
    })
end

function Gota:chooseRaindropCollection(raindrop, source_context)
    self:showProgress(_("Loading collections..."))
    local structure, err = self.api:getCollectionStructure()
    self:hideProgress()
    Gota.rememberCollectionAccess(self, structure)
    if not structure then
        self:notify(_("Error retrieving collections:") .. "\n" .. (err or _("Unknown error")), 4)
        return
    end
    local items = {{
        text = _("Unsorted (inbox)"),
        callback = Gota.networkCallback(self, function()
            NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
                local moved = self:updateCurrentRaindrop(raindrop,
                    { collection = { ["$id"] = -1 } }, _("Bookmark moved"),
                    self.widgets.collection_picker, source_context)
                if moved then
                    self:closeWidget("collections_menu")
                    self:closeWidget("collection_actions_menu")
                end
            end))
        end),
    }}
    local collection_items = self.ui_builder:buildCollectionItems(structure, Gota.networkCallback(self, function(id)
        NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
            local moved = self:updateCurrentRaindrop(raindrop,
                { collection = { ["$id"] = id } }, _("Bookmark moved"),
                self.widgets.collection_picker, source_context)
            if moved then
                self:closeWidget("collections_menu")
                self:closeWidget("collection_actions_menu")
            end
        end))
    end), { collapsed_groups = {}, expand_all_groups = true,
        access_for = function(collection) return Gota.collectionAccessLevel(self, collection._id) end })
    for _, item in ipairs(collection_items) do items[#items + 1] = item end
    self:closeWidget("collection_picker")
    local menu = self.ui_builder:createMenu(_("Move to collection"), items, { items_max_lines = 2 })
    Windows.show(self, "collection_picker", menu)
end

function Gota:confirmTrashRaindrop(raindrop, context_collection_id, source_context)
    local item_collection_id = raindrop.collection and raindrop.collection["$id"]
    if tonumber(context_collection_id) == -99 or tonumber(item_collection_id) == -99 then
        self:notify(_("This item is already in Trash; permanent deletion is not supported."), 4)
        return
    end
    self.dialogs:confirmMoveToTrash(raindrop.title, Gota.networkCallback(self, function()
        NetworkMgr:runWhenOnline(Gota.networkCallback(self, function()
            self:showProgress(_("Moving bookmark to Trash..."))
            local response, err = self.api:trashRaindrop(raindrop._id,
                item_collection_id or context_collection_id)
            self:hideProgress()
            if response then
                self:toast(_("Bookmark moved to Trash"))
                self:closeWidget("article_menu")
                self:closeWidget("collections_menu")
                self:closeWidget("collection_actions_menu")
                if source_context and type(source_context.reload) == "function" then
                    source_context.reload(nil)
                else
                    self:showRaindrops(0, _("All articles"), 0)
                end
            else
                self:notify(_("Could not move bookmark to Trash: ") .. (err or _("Unknown error")), 4)
            end
        end))
    end))
end

-- ========== TOKEN TEST ==========

function Gota:testToken(test_token)
    if not test_token or test_token == "" then
        self:notify(_("Warning: Empty token, cannot test"), 3)
        return
    end

    if #test_token < 10 then
        self:notify(_("Warning: Token seems very short, but it will be tested anyway"), 2)
    end

    self:showProgress(_("Testing token..."))
    local user_data, err = self.api:testToken(test_token)
    self:hideProgress()

    if user_data and user_data.user then
        local user_name = user_data.user.fullName or user_data.user.email or _("Verified user")
        local pro_status = user_data.user.pro and _(" (PRO)") or ""
        self:notify(_("Valid token!\nUser: ") .. user_name .. pro_status, 4)
    else
        self:notify(_("Error with token:\n") .. (err or _("Invalid token")), 5)
    end
end

-- Every public entry point that reaches the API resumes in a Trapper coroutine.
-- Keeping this at the boundary also covers Dispatcher and FileManager callbacks.
for method_index, name in ipairs({ "showCollections", "showRaindrops", "showAdvancedSearchDialog",
    "showRaindropContent", "searchRaindrops", "showHighlights", "updateCurrentRaindrop",
    "chooseRaindropCollection", "testToken" }) do
    local method = Gota[name]
    Gota[name] = function(self, ...)
        if not self.operations then return method(self, ...) end
        if self.settings:getSessionGeneration() ~= self.session_generation then
            self:resetAuthenticatedNavigation()
            if name == "showRaindropContent" or name == "updateCurrentRaindrop"
                or name == "chooseRaindropCollection" then
                self:notify(_("The account changed; reopen the article before continuing"), 4)
                return
            end
        end
        local args = { n = select("#", ...), ... }
        return self:runNetworkAction(function() return method(self, unpack(args, 1, args.n)) end)
    end
end

return Gota
