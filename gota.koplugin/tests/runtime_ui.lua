-- Native LuaJIT widget tests. Run from the KOReader build directory with
-- KO_HOME="$(mktemp -d /tmp/gota-ui-qa.XXXXXX)" ./luajit /.../tests/runtime_ui.lua
local home = assert(os.getenv("KO_HOME"))
assert(home:match("/gota%-ui%-qa%.[%w]+$"), "Use a fresh gota-ui-qa.XXXXXX directory")
require("setupkoenv")
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
assert(DataStorage:getDataDir() == home)
local settings_file = DataStorage:getSettingsDir() .. "/gota.lua"
assert(not lfs.attributes(settings_file) and not lfs.attributes(settings_file .. ".old"))
local plugin = assert(arg[0]:match("^(.+)/tests/runtime_ui%.lua$"))
package.path = plugin .. "/?.lua;" .. package.path
G_defaults = require("luadefaults"):open()
G_reader_settings = require("luasettings"):open(home .. "/settings.reader.lua")
G_reader_settings:saveSetting("virtual_keyboard_enabled", true)
G_reader_settings:saveSetting("flash_ui", false)
local Device = require("device")
require("document/canvascontext"):init(Device)
require("gettext").changeLang("es")
local UI = require("ui/uimanager")
local Windows = require("gota_windows")
local screen = Device.screen
local w, h = screen:getWidth(), screen:getHeight()
print("SIZE", w, h, screen:getDPI())
if os.getenv("GOTA_QA_SIZE") then
    assert(w .. "x" .. h == os.getenv("GOTA_QA_SIZE"), "Unexpected SDL geometry. Check GOTA_SDL_SCALE.")
    assert(screen:getDPI() == tonumber(os.getenv("EMULATE_READER_DPI")))
end
local Gota = dofile(plugin .. "/main.lua")
local owner = setmetatable({widgets = {}}, {__index = Gota})
local widgets = owner.widgets
local builder = require("gota_ui_builder"):new()
local dialogs = require("gota_dialogs"):new(owner)
local processor = require("gota_content_processor"):new()
owner.ui_builder, owner.content_processor, owner.dialogs = builder, processor, dialogs

local function render(name, widget)
    UI:forceRePaint()
    local box = widget.dialog_frame or widget.frame or widget.movable or widget
    local size = box:getSize()
    local available = widget.dialog_frame and widget[1].dimen.h or h
    print("FRAME", name, size.w, size.h, "available", available)
    screen.bb:writePNG(home .. "/" .. name .. ".png")
    assert(size.h <= available and size.w <= w, "overflow: " .. name)
    if widget.dialog_frame then assert(widget:isKeyboardVisible(), "keyboard missing") end
end

local token = dialogs:showTokenDialog(string.rep("x", 400), {})
render("token", token)
assert(token.text_type == "password")
token.button_table:getButtonById("help").callback()
assert(not token:isKeyboardVisible())
render("help", widgets.detail_viewer)
widgets.detail_viewer:onClose()
assert(token:isKeyboardVisible())
token:onCloseDialog()
assert(not widgets.token_dialog and not widgets.detail_viewer)

local saved_path
local path = dialogs:showDownloadPathInputDialog(string.rep("carpeta/", 70), {
    validate = function(value) return value .. "normalizada" end,
    save = function(value) saved_path = value; return true end,
    notify = function(text) assert(#text < 160) end,
})
render("path", path)
path.buttons[1][2].callback()
local preview = assert(widgets.detail_viewer)
assert(not path:isKeyboardVisible() and not saved_path)
render("normalized", preview)
preview:onClose()
assert(path:isKeyboardVisible() and not saved_path)
path.buttons[1][2].callback()
widgets.detail_viewer.buttons_table[1][1].callback()
assert(saved_path == string.rep("carpeta/", 70) .. "normalizada")
assert(not widgets.folder_editor and not widgets.detail_viewer)

local note = dialogs:showEditNoteDialog(string.rep("Nota à 🙂. ", 400), {})
render("note", note)
note:onCloseDialog()
local tags_editor = dialogs:showEditTagsDialog({"historia", "artes", "Diseño y edición"}, {})
render("tags", tags_editor)
tags_editor:onCloseDialog()
assert(not widgets.edit_dialog)

local tags = {}
for i = 1, 10 do tags[i] = { _id = "tag " .. i, count = i } end
local submitted, message
local page = dialogs:showAdvancedSearchDialog({tags=tags, types={{_id="link", count=5}}}, {}, {
    build_summary = function(state)
        return builder.buildActiveFilterSummary(state, {collection_name="Biblioteca"}, "-created")
    end,
    notify = function(text) message = text end,
    on_search = function(state, filters) submitted = {state, filters} end,
})
render("advanced", page)
local function tapRow(label)
    for _, row in ipairs(page.kv_pairs) do
        if row[1] == require("gota_gettext")(label) then return row.callback() end
    end
    error("missing row " .. label)
end
tapRow("Text")
local input = widgets.filter_editor
input:setInputText("narrativa")
render("criteria", input)
input.buttons[1][2].callback()
assert(not widgets.filter_editor)
tapRow("Tag")
local picker = widgets.filter_picker
picker:onMenuSelect(picker.item_table[3])
tapRow("Type")
picker = widgets.filter_picker
picker:onMenuSelect(picker.item_table[2])
tapRow("Quick filters")
picker = widgets.filter_picker
picker.buttons[1][1].callback()
assert(picker.buttons[1][1].checked_func())
picker:onClose()
tapRow("Match")
tapRow("Created")
input = widgets.filter_editor
input:setInputText("2025-02-29")
input.buttons[1][2].callback()
assert(message and widgets.filter_editor == input, "invalid date closed editor")
input:setInputText(">2024-02-29")
input.buttons[1][2].callback()
render("filters", page)
tapRow("Summary")
assert(widgets.detail_viewer.text:find("narrativa", 1, true))
widgets.detail_viewer:onClose()
tapRow("Search")
assert(not widgets.advanced_search_dialog)
assert(submitted[1].term == "narrativa" and submitted[2].tag == "tag 1" and
    submitted[2].type == "link" and submitted[2].important and submitted[2].match_or and
    submitted[2].created == ">2024-02-29")
print("PASS advanced filters, keyboard, validation, help and state")

local resumed
page = dialogs:showAdvancedSearchDialog({}, submitted[1], {
    build_summary = function(state) return state.term end,
    on_state_change = function(state) resumed = state end,
    on_search = function() error("unexpected search") end,
    notify = function() error("unexpected error") end,
})
assert(page.kv_pairs[3][2] == "narrativa")
page:goToPage(page.pages)
tapRow("Clear filters")
assert(page.show_page == page.pages)
page:onClose()
assert(resumed and resumed.term == "" and not resumed.quick.important and resumed.more.created == "")
assert(not widgets.advanced_search_dialog)

local article = {
    _id=42, title="Una mirada a la historia de la imprenta y los libros",
    domain="ejemplo.es", link="https://example.org/", note="Comentario",
    cache={status="ready", text="<article>" .. string.rep(
        "<p>Primer párrafo de la noticia con una explicación algo más larga. Prueba de tamaño.</p>" ..
        "<p>Segundo párrafo. El 50%.</p><ul><li>Primero<ul><li>Subnivel</li></ul></li></ul>", 8) .. "</article>"},
}
owner:showRaindropCachedContent(article)
local viewer = assert(widgets.text_viewer)
render("reader", viewer)
assert(viewer.is_txt and viewer.auto_para_direction)
local function checkButtons()
    assert(#viewer.buttons_table == 2 and #viewer.buttons_table[1] == 2)
    for _, id in ipairs({"find", "top", "bottom"}) do assert(viewer.button_table:getButtonById(id)) end
end
checkButtons()
viewer.text_font_size = 24
viewer:reinit()
checkButtons()
render("larger", viewer)
viewer.button_table:getButtonById("bottom").callback()
local ratio = viewer.box_widget:getVisibleHeightRatios()
assert(ratio > 0)
viewer.buttons_table[1][2].callback()
render("actions", widgets.content_actions)
assert(#widgets.content_actions.buttons == 4)
widgets.content_actions.buttons[1][1].callback()
assert(widgets.detail_viewer and widgets.text_viewer == viewer and not widgets.content_actions)
widgets.detail_viewer:onClose()
assert(viewer.box_widget:getVisibleHeightRatios() == ratio)
viewer.button_table:getButtonById("top").callback()
viewer.search_value = "párrafo"
viewer:findInText()
assert(viewer._find_next)
local notification = UI:getTopmostVisibleWidget()
if notification and notification.onTapClose == require("ui/widget/infomessage").onTapClose then
    notification:onTapClose()
end
checkButtons()
viewer:onClose()
assert(not widgets.text_viewer)
owner:showRaindropNotes(article)
assert(widgets.detail_viewer.text_type == "bookmark")
owner:closeWidget("detail_viewer")
assert(not widgets.detail_viewer)
print("PASS native viewer, typography, Find, actions, return position and both closes")

local menu = builder:createMenu(article.title, builder:buildArticleMenu(article, nil, {}))
Windows.show(owner, "article_menu", menu)
render("article", menu)
assert(menu.item_table[2].dim and menu.item_table[2].select_enabled == false)
menu:onClose()
assert(not widgets.article_menu)
local trash = dialogs:confirmMoveToTrash(string.rep("Muy largo ", 120), function() error("cancelled") end)
render("trash", trash)
trash:onClose()

local selected
local items = {}
for index = 1, 60 do
    items[index] = { text = string.rep("Un título largo ", 10) .. index,
        callback = function() selected = index end }
end
menu = builder:createMenu("Gota", items, {items_max_lines=2, multilines_forced=true})
Windows.show(owner, "raindrops_menu", menu)
menu:onGotoPage(2)
menu:onSelectByShortCut(nil, {key=menu.item_shortcuts[1]})
assert(selected == menu.page_items[2][1])
print("PASS visible shortcut", selected, "fixed index would be", menu.perpage + 1)
owner:closeAllWidgets()
assert(not next(widgets), "stale owner reference")

-- LuaSettings creates its .old backup only after a minute. Backdate this
-- synthetic fixture, never a user's settings, to exercise that path.
local settings = require("gota_settings"):new()
if os.getenv("GOTA_QA_SIZE") then
    assert(not settings:getFullDownloadPath(), "external symlink in the default folder")
    print("PASS default export folder rejects external symlink")
end
owner.settings = settings
owner:showSortPicker()
render("sort", widgets.sort_dialog)
assert(widgets.sort_dialog.buttons[1][1].checked_func())
owner:closeWidget("sort_dialog")
owner:showCacheLimitPicker()
render("limits", widgets.cache_limits)
assert(widgets.cache_limits.buttons[2][2].checked_func())
owner:closeWidget("cache_limits")
settings:setToken("synthetic-one")
assert(settings:save())
-- Even matching backup values cannot prove a successful write.
assert(os.rename(settings_file, settings_file .. ".old"))
local flush = settings.config.flush
settings.config.flush = function(self) return self end
settings:setToken("pending")
settings:setToken("synthetic-one")
assert(not settings:save() and lfs.attributes(settings_file .. ".old"))
settings.config.flush = flush
assert(os.rename(settings_file .. ".old", settings_file))
assert(lfs.touch(settings_file, os.time()-120, os.time()-120))
settings:setToken("synthetic-two")
assert(settings:save())
assert(not lfs.attributes(settings_file .. ".old"))
assert(lfs.touch(settings_file, os.time()-120, os.time()-120))
assert(settings:clearToken())
assert(not lfs.attributes(settings_file .. ".old"))
assert(os.rename(settings_file, home .. "/saved-test-settings.lua"))
assert(dofile(plugin .. "/gota_settings.lua"):new():getToken() == "")
print("PASS synthetic credential replacement, removal and restart")
