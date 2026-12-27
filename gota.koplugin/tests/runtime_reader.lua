-- Run ONLY as a late patch inside an isolated runtime. tests/run_simulator.sh
-- installs it in a disposable profile. No Raindrop account.
local home = assert(os.getenv("GOTA_QA_HOME"))
assert(home == os.getenv("KO_HOME") and home == require("datastorage"):getDataDir()
    and home:match("/gota%-reader%-qa%.[%w]+$"), "Requires an isolated Gota QA home")
local UI = require("ui/uimanager")
local function later(action)
    UI:scheduleIn(0.55, function()
        local ok, err = xpcall(action, debug.traceback)
        if not ok then
            print("FAIL Gota reader", err)
            UI:quit(1)
        end
    end)
end
local function plugin()
    return assert(require("pluginloader"):getPluginInstance("gota"), "missing Gota owner")
end
local function capture(name)
    require("device").screen.bb:writePNG(home .. "/" .. name .. ".png")
end
local path
local function returned()
    assert(not require("apps/reader/readerui").instance, "reader still open")
    local menu = assert(plugin().widgets.offline_menu, "offline library did not resume")
    assert(menu.item_table[1].text:find("Gota QA", 1, true))
    local progress = tonumber(menu.item_table[1].text:match("(%d+)%%"))
    assert(progress and progress > 0, "missing reading progress")
    print("Gota HTML progress", progress)
    capture("returned")
    print("PASS Gota ReaderUI opened HTML, reloaded and returned to offline library")
    UI:quit()
end
local function checkReader()
    local reader = assert(require("apps/reader/readerui").instance)
    assert(reader.document.file == path and reader.document:getPageCount() > 1)
    assert(plugin().article_manager.gota_reader:canReturn())
    assert(plugin().article_manager.gota_reader:shouldNormalize(path))
    return reader
end
local function reloaded()
    checkReader()
    assert(plugin().article_manager.gota_reader:onReturn())
    later(returned)
end
local function opened()
    local reader = checkReader()
    capture("reader-html")
    print("Gota HTML pages", reader.document:getPageCount())
    reader:reloadDocument()
    later(reloaded)
end
later(function()
    -- Fresh profiles can show color-screen and cover-cache notices.
    local InfoMessage = require("ui/widget/infomessage")
    for i = 1, 2 do
        local top = UI:getTopmostVisibleWidget()
        if not top or top.onTapClose ~= InfoMessage.onTapClose then break end
        top:onTapClose()
    end
    local owner = plugin()
    local dir = owner.settings:getFullDownloadPath():gsub("/+$", "")
    assert(dir == home .. "/gota_articles")
    require("util").makePath(dir)
    path = dir .. "/42_Gota_QA.html"
    local file = assert(io.open(path, "wb"))
    file:write([[<!DOCTYPE html><html lang="es"><head><meta charset="utf-8">
        <title>Gota QA</title><style>p {font-size:42px}</style></head>
        <body><nav>HIDDEN-NAV</nav><article><h1>El taller de imprenta</h1>]],
        string.rep("<p>En el taller se fundían letras de plomo. Los impresores ordenaban las piezas con cuidado antes de entintar la página.</p>", 75),
        "</article></body></html>")
    assert(file:close())
    owner:showOfflineLibrary()
    local menu = assert(owner.widgets.offline_menu)
    assert(menu.item_table[1].text:find("Gota QA", 1, true), menu.item_table[1].text)
    menu:onMenuSelect(menu.item_table[1])
    later(opened)
end)
