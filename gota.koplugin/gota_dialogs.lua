--[[
    Dialogs Module for Gota Plugin
    Handles all dialog creation and management
]]

local InputDialog = require("ui/widget/inputdialog")
local TextViewer = require("ui/widget/textviewer")
local Screen = require("device").screen
local ContentProcessor = require("gota_content_processor")
local Windows = require("gota_windows")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local util = require("util")
local _ = require("gota_gettext")
local Version = require("gota_version")
local Raindrop = require("gota_raindrop")

local Dialogs = {}

-- Delegate frame size, line wrapping, direction, font preferences and the
-- standard navigation row to KOReader. Never interpret remote text as HTML.
function Dialogs:showText(title, text, text_type, buttons, name)
    return Windows.show(self.parent, name or "detail_viewer", TextViewer:new{
        title = ContentProcessor.sanitizeUTF8(title):gsub("%s+", " "),
        text = ContentProcessor.sanitizeUTF8(text):gsub("[%z\1-\8\11\12\14-\31\127]", ""),
        text_type = text_type or "general",
        buttons_table = buttons,
        add_default_buttons = true,
    })
end

-- The virtual keyboard is modal. Hide it while a non-modal viewer is
-- above the editor and restore it only when the user returns to editing.
function Dialogs:showEditorText(editor, title, text, buttons)
    local visible = editor:isKeyboardVisible()
    if visible then editor:onCloseKeyboard() end
    local viewer = self:showText(title, text, "general", buttons)
    if visible then viewer.close_callback = function() editor:onShowKeyboard() end end
    return viewer
end

function Dialogs:new(parent)
    local o = {}
    setmetatable(o, self)
    self.__index = self
    
    o.parent = parent  -- Referencia al plugin principal
    
    return o
end

-- ========== TOKEN DIALOG ==========

function Dialogs:showTokenDialog(current_token, callbacks)
    local token_dialog  -- Declarar antes para que los callbacks puedan acceder
    token_dialog = InputDialog:new{
        title = _("Raindrop.io Access Token"),
        input_hint = _("Paste the test token"),
        -- The password toggle is added after InputDialog measures the text.
        -- Bound the scrolling field independently of pasted token length.
        text_height = Screen:scaleBySize(56),
        input = current_token,
        text_type = "password",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(token_dialog)
                    end,
                },
                {
                    text = _("Help"),
                    id = "help",
                    callback = function()
                        self:showEditorText(token_dialog, _("Raindrop.io Access Token"), table.concat({
                            _("Open this page on another device"),
                            "https://app.raindrop.io/settings/integrations",
                            _("Create an app, copy its test token and paste it in Gota. Gota uses a personal token and does not support OAuth sign-in."),
                            _("Keep the token private. It is stored as plain text on this device. Leave HTTPS verification enabled."),
                        }, "\n\n"))
                    end,
                },
                {
                    text = _("Test"),
                    callback = function()
                        local test_token = token_dialog:getInputText()
                        if test_token and test_token ~= "" then
                            test_token = test_token:gsub("^%s+", ""):gsub("%s+$", "")
                            if test_token ~= "" and not test_token:find("%c") then
                                NetworkMgr:runWhenOnline(function()
                                    callbacks.test(test_token)
                                end)
                            else
                                callbacks.notify(_("Please enter a token to test"))
                            end
                        else
                            callbacks.notify(_("Please enter a token to test"))
                        end
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local new_token = token_dialog:getInputText()
                        if new_token and new_token ~= "" then
                            new_token = new_token:gsub("^%s+", ""):gsub("%s+$", "")
                            
                            if new_token == "" or new_token:find("%c") then
                                callbacks.notify(_("Please enter a valid token"), 2)
                                return
                            end
                            
                            if #new_token < 10 then
                                callbacks.notify(_("Warning: Token seems very short, but it will be saved anyway"), 3)
                            end
                            
                            local success, err = callbacks.save(new_token)
                            if success then
                                UIManager:close(token_dialog)
                                callbacks.notify(err or _("Token saved successfully"), err and 8 or 3)
                            else
                                callbacks.notify(_("Error saving configuration: ") .. (err or _("Unknown error")))
                            end
                        else
                            callbacks.notify(_("Please enter a valid token"), 2)
                        end
                    end,
                }
            }
        },
    }
    
    Windows.show(self.parent, "token_dialog", token_dialog)
    token_dialog:onShowKeyboard()
    
    return token_dialog
end

local function confirm(parent, name, text, ok_text, callback)
    return Windows.show(parent, name, require("ui/widget/confirmbox"):new{
        text = text,
        ok_text = ok_text,
        -- Let ConfirmBox close its modal before starting a network action.
        ok_callback = function() UIManager:nextTick(callback) end,
    })
end

function Dialogs:confirmRemoveToken(callback)
    return confirm(self.parent, "remove_token_dialog", _("Remove the local access token?") .. "\n\n" ..
        _("This removes Gota's local copy. It does not revoke the token in Raindrop.io."),
        _("Remove token"), callback)
end

-- ========== DOWNLOAD PATH DIALOG ==========

function Dialogs:showDownloadPathDialog(current_path, callbacks)
    local ButtonDialog = require("ui/widget/buttondialog")
    
    local full_path = callbacks.get_data_dir() .. "/" .. current_path .. "/"
    
    local button_dialog
    button_dialog = ButtonDialog:new{
        title = _("Export folder"),
        buttons = {
            {{
                text = _("Current folder"),
                callback = function()
                    self:showText(_("Full path"), full_path .. "\n\n" ..
                        _("Saved copies and annotated exports are written here. The full reader uses a temporary file instead."))
                end,
            }},
            {
                {
                    text = _("Browse folders"),
                    callback = function()
                        UIManager:close(button_dialog)
                        self:showFolderPicker(callbacks)
                    end,
                },
            },
            {
                {
                    text = _("Enter folder name manually"),
                    callback = function()
                        UIManager:close(button_dialog)
                        self:showDownloadPathInputDialog(current_path, callbacks)
                    end,
                },
            },
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(button_dialog)
                    end,
                },
            },
        },
    }
    
    Windows.show(self.parent, "folder_dialog", button_dialog)
    return button_dialog
end

local function notifyFolder(callbacks, path)
    local preview, truncated = require("gota_ui_builder").truncateUTF8ByCharacters(path, 80)
    callbacks.notify(_("Folder configured: ") .. preview .. (truncated and "…" or ""), 3)
end

function Dialogs:showFolderPicker(callbacks)
    local ffiUtil = require("ffi/util")
    local PathChooser = require("ui/widget/pathchooser")
    local configured_data_dir = callbacks.get_data_dir():gsub("/+$", "")
    local data_dir = ffiUtil.realpath(configured_data_dir) or configured_data_dir
    
    local path_chooser
    path_chooser = PathChooser:new{
        title = _("Long-press a folder to choose it"),
        path = data_dir,
        select_directory = true,
        select_file = false,
        show_files = false,
        show_hidden = false,
        onConfirm = function(folder_path)
            local canonical_folder = ffiUtil.realpath(folder_path) or folder_path
            local relative_path
            if canonical_folder == data_dir then
                relative_path = "gota_articles"
            elseif canonical_folder:sub(1, #data_dir + 1) == data_dir .. "/" then
                relative_path = canonical_folder:sub(#data_dir + 2):gsub("/+$", "")
            else
                callbacks.notify(_("Please select a folder inside the KOReader data folder"), 3)
                UIManager:nextTick(function() self:showFolderPicker(callbacks) end)
                return
            end

            local success, err, stored_path = callbacks.save(relative_path)

            if success then
                notifyFolder(callbacks, stored_path or relative_path)
            else
                callbacks.notify(_("Error saving: ") .. (err or _("Unknown error")))
                UIManager:nextTick(function() self:showFolderPicker(callbacks) end)
            end
        end,
    }
    
    Windows.show(self.parent, "folder_picker", path_chooser)
    return path_chooser
end

function Dialogs:showDownloadPathInputDialog(current_path, callbacks)
    local path_dialog
    local function savePath(path)
        local success, err, stored_path = callbacks.save(path)
        if success then
            UIManager:close(path_dialog)
            notifyFolder(callbacks, stored_path or path)
        else
            if not path_dialog:isKeyboardVisible() then path_dialog:onShowKeyboard() end
            callbacks.notify(_("Error saving: ") .. (err or _("Unknown error")))
        end
    end
    path_dialog = InputDialog:new{
        title = _("Export folder"),
        input_hint = _("Enter the folder name for saved copies and annotated exports"),
        input = current_path,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(path_dialog)
                    end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local new_path = path_dialog:getInputText()
                        if new_path and new_path ~= "" then
                            local normalized, validation_error = callbacks.validate(new_path)
                            if not normalized then
                                callbacks.notify(_("Invalid export folder: ") ..
                                    (validation_error or _("Unknown error")), 3)
                                return
                            end
                            if normalized ~= new_path then
                                local confirm_dialog
                                confirm_dialog = self:showEditorText(path_dialog, _("The folder will be saved as:"),
                                    normalized, {{
                                        { text = _("Use this folder"), callback = function()
                                            UIManager:close(confirm_dialog)
                                            savePath(normalized)
                                        end },
                                    }})
                            else
                                savePath(normalized)
                            end
                        else
                            callbacks.notify(_("Please enter a folder name"), 2)
                        end
                    end,
                }
            }
        },
    }
    
    Windows.show(self.parent, "folder_editor", path_dialog)
    path_dialog:onShowKeyboard()
    
    return path_dialog
end

-- ========== SEARCH DIALOG ==========

function Dialogs:showSearchDialog(on_search_callback, on_cancel_callback)
    local search_dialog  -- Declarar antes para que los callbacks puedan acceder
    search_dialog = InputDialog:new{
        title = _("Search articles"),
        input = "",
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(search_dialog)
                        if on_cancel_callback then
                            on_cancel_callback()
                        end
                    end,
                },
                {
                    text = _("Search"),
                    is_enter_default = true,
                    callback = function()
                        local search_term = search_dialog:getInputText()
                        if search_term then
                            search_term = search_term:gsub("^%s*(.-)%s*$", "%1")
                        end
                        if search_term and search_term ~= "" then
                            UIManager:close(search_dialog)
                            NetworkMgr:runWhenOnline(function()
                                on_search_callback(search_term)
                            end)
                        else
                            if on_cancel_callback then
                                on_cancel_callback(_("Please enter a search term"))
                            end
                        end
                    end,
                }
            }
        },
    }
    
    Windows.show(self.parent, "search_dialog", search_dialog)
    search_dialog:onShowKeyboard()
    
    return search_dialog
end

-- ========== DEBUG INFO VIEWER ==========

function Dialogs:showDebugInfo(debug_info_table, server_url, transport_security)
    local debug_info = _("GOTA PLUGIN DEBUG v") .. Version.version .. "\n"
    debug_info = debug_info .. "\n"
    local token_status = debug_info_table.token_status == "configured" and
        _("configured") or _("not configured")
    debug_info = debug_info .. _("Token status: ") .. token_status .. "\n"
    debug_info = debug_info .. _("Configuration file: ") .. debug_info_table.settings_file .. "\n\n"
    
    if debug_info_table.file_exists then
        debug_info = debug_info .. _("File exists: yes") .. "\n"
        debug_info = debug_info .. _("File size: ") .. debug_info_table.file_size .. " " .. _("bytes") .. "\n"
        debug_info = debug_info .. _("(Content hidden for security)") .. "\n\n"
    else
        debug_info = debug_info .. _("File exists: no") .. "\n\n"
    end
    
    debug_info = debug_info .. "\n" .. _("Server URL: ") .. server_url
    debug_info = debug_info .. "\n" .. _("KOReader target: ") .. Version.target_koreader
    if transport_security then
        debug_info = debug_info .. "\n" .. _("TLS encryption: ") ..
            (transport_security.encrypted and _("available") or _("not available"))
        debug_info = debug_info .. "\n" .. _("Remote TLS authentication: ") ..
            (transport_security.peer_authenticated and
                transport_security.hostname_verified and _("available") or _("not available"))
    end
    if debug_info_table.max_cache_memory_mib then
        debug_info = debug_info .. "\n" .. _("Text memory limit: ") ..
            tostring(debug_info_table.max_cache_memory_mib) .. " MiB"
    end
    if debug_info_table.max_cache_file_mib then
        debug_info = debug_info .. "\n" .. _("Reader file limit: ") ..
            tostring(debug_info_table.max_cache_file_mib) .. " MiB"
    end
    debug_info = debug_info .. "\n" ..
        _("Modules: API, Compression, Settings, ContentProcessor, GotaReader, UIBuilder, Dialogs, ArticleManager")
    
    return self:showText(_("Debug information — Gota"), debug_info, "code")
end

-- ========== LINK INFO VIEWER ==========

function Dialogs:showLinkInfo(raindrop)
    if not raindrop or not raindrop.link then
        return nil
    end
    
    local content = _("Article URL:") .. "\n\n"
    content = content .. raindrop.link .. "\n\n"
    content = content .. _("Cannot be opened directly in KOReader.") .. "\n"
    content = content .. _("Use this URL to open the article on another device.")
    
    return self:showText(_("Article link"), content)
end

function Dialogs:showArticleInfo(raindrop, formatted_info, title, text_type)
    return self:showText(title or _("Article information"), formatted_info, text_type or "book_info")
end

function Dialogs:showContentViewer(title, content, buttons_table)
    return self:showText(title, content, "general", buttons_table, "text_viewer")
end

function Dialogs:showContentActions(raindrop, callbacks)
    local dialog
    local buttons = {}
    local function add(label, action)
        buttons[#buttons + 1] = {{ text = label, callback = function()
            UIManager:close(dialog)
            action()
        end }}
    end
    if raindrop.link and raindrop.link ~= "" then add(_("Show article URL"), callbacks.show_link) end
    add(_("Save original copy"), callbacks.save_html)
    if (raindrop.note and raindrop.note ~= "") or
       (type(raindrop.highlights) == "table" and #raindrop.highlights > 0) then
        add(_("Export with notes & highlights"), callbacks.save_html_with_notes)
    end
    buttons[#buttons + 1] = {{ text = _("Cancel"), id = "close",
        callback = function() UIManager:close(dialog) end }}
    dialog = require("ui/widget/buttondialog"):new{ title = _("Actions"), buttons = buttons }
    return Windows.show(self.parent, "content_actions", dialog)
end

-- ========== ADVANCED SEARCH DIALOG ==========

function Dialogs:showAdvancedSearchDialog(filters_data, initial_state, callbacks)
    return require("gota_search_dialog").show(self, filters_data, initial_state, callbacks)
end

local function normalizeTagsInput(value)
    local tags, seen = {}, {}
    for line in tostring(value or ""):gmatch("[^\r\n]+") do
        local tag = line:gsub("^%s+", ""):gsub("%s+$", "")
        local key = util.stringLower and util.stringLower(tag) or tag:lower()
        if tag ~= "" and not seen[key] then
            seen[key] = true
            tags[#tags + 1] = tag
        end
    end
    return tags
end

Dialogs.normalizeTagsInput = normalizeTagsInput

function Dialogs:showEditNoteDialog(current_note, callbacks)
    local dialog
    dialog = InputDialog:new{
        title = _("Edit note"), input = current_note or "", allow_newline = true,
        use_available_height = true,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), callback = function()
                local note = dialog:getInputText() or ""
                if Raindrop.utf8CharacterCount(note) > 10000 then
                    callbacks.notify(_("Note must contain at most 10,000 characters"), 3) return
                end
                callbacks.save(note, dialog)
            end },
        }},
    }
    Windows.show(self.parent, "edit_dialog", dialog)
    dialog:onShowKeyboard()
    return dialog
end

function Dialogs:showEditTagsDialog(tags, callbacks)
    local dialog
    dialog = InputDialog:new{
        title = _("Edit tags"),
        description = _("Enter one tag per line"),
        input = table.concat(type(tags) == "table" and tags or {}, "\n"), allow_newline = true,
        use_available_height = true,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            { text = _("Save"), callback = function()
                callbacks.save(normalizeTagsInput(dialog:getInputText()), dialog)
            end },
        }},
    }
    Windows.show(self.parent, "edit_dialog", dialog)
    dialog:onShowKeyboard()
    return dialog
end

function Dialogs:confirmMoveToTrash(title, callback)
    local UIBuilder = require("gota_ui_builder")
    local preview, truncated = UIBuilder.truncateUTF8ByCharacters(
        tostring(title or _("Untitled")):gsub("%s+", " "), 96)
    return confirm(self.parent, "trash_dialog",
        _("Move to Trash?") .. "\n\n" .. preview .. (truncated and "…" or ""),
        _("Move to Trash"), callback)
end

return Dialogs
