--[[
    Gota Article Manager Module
    Handles all article-related operations: viewing, downloading, opening in reader
]]

local DataStorage = require("datastorage")
local logger = require("logger")
local util = require("util")
local _ = require("gota_gettext")

local OfflineLibrary = require("gota_offline_library")

local ArticleManager = {}

local CACHE_STATE_FIELD = "_gota_cache_state"
local DETACHED_FIELD = "_gota_detached_item"
local FULL_ITEM_FIELD = "_gota_full_item"

local function hasContent(value)
    return type(value) == "string" and value:find("%S") ~= nil
end

-- API responses are cached as mutable Lua tables. Never attach downloaded HTML
-- or local state to those shared tables: a permanent copy can be several MB.
local function copyRaindrop(source)
    if type(source) ~= "table" then
        return source
    end

    local copy = {}
    for key, value in pairs(source) do
        if key ~= CACHE_STATE_FIELD then
            copy[key] = value
        end
    end
    if type(source.cache) == "table" then
        copy.cache = {}
        for key, value in pairs(source.cache) do
            copy.cache[key] = value
        end
    end
    copy[DETACHED_FIELD] = true
    return copy
end

local function truncateUTF8ByBytes(value, limit)
    if #value <= limit then
        return value
    end

    local index = 1
    local last_complete = 0
    while index <= #value and index <= limit do
        local first = value:byte(index)
        local length = 1
        if first and first >= 0xC2 and first <= 0xDF then
            length = 2
        elseif first and first >= 0xE0 and first <= 0xEF then
            length = 3
        elseif first and first >= 0xF0 and first <= 0xF4 then
            length = 4
        end
        if index + length - 1 > limit then
            break
        end
        last_complete = index + length - 1
        index = index + length
    end
    return value:sub(1, last_complete)
end

local function writeFileAtomically(filename, contents)
    local temporary = filename .. ".part"
    local file, open_error = io.open(temporary, "wb")
    if not file then
        return nil, open_error
    end

    local call_ok, write_result, write_error = pcall(file.write, file, contents)
    local close_call_ok, close_result, close_error = pcall(file.close, file)
    if not call_ok or not write_result or not close_call_ok or not close_result then
        os.remove(temporary)
        local failure = (not call_ok and write_result) or write_error or
            (not close_call_ok and close_result) or close_error or "write failed"
        return nil, tostring(failure)
    end

    local rename_ok, rename_error = os.rename(temporary, filename)
    if not rename_ok then
        os.remove(temporary)
        return nil, rename_error
    end
    return true
end

local function ensureDirectory(path, lfs)
    if not path or path == "" then return nil end
    local mode = lfs.attributes(path, "mode")
    if mode == "directory" then
        return true
    elseif mode ~= nil then
        return nil, "download path is not a directory"
    end
    return util.makePath(path)
end

ArticleManager.copyRaindrop = copyRaindrop

local function cacheFitsLimit(raindrop, limit)
    local size = raindrop and raindrop.cache and tonumber(raindrop.cache.size) or nil
    if size and limit and size > limit then
        return nil, string.format(_("Permanent copy is %.1f MiB; configured limit is %.1f MiB"),
            size / 1048576, limit / 1048576)
    end
    return true, nil
end

ArticleManager.cacheFitsLimit = cacheFitsLimit

function ArticleManager:adoptFullArticle(source)
    local detached = copyRaindrop(source)
    if type(detached) == "table" then detached[FULL_ITEM_FIELD] = true end
    return detached
end

function ArticleManager:new(api, content_processor, gota_reader, callbacks)
    local o = {}
    setmetatable(o, self)
    self.__index = self

    o.api = api
    o.content_processor = content_processor
    o.gota_reader = gota_reader
    o.callbacks = callbacks  -- notify, showProgress, hideProgress
    o.settings = nil  -- Se establecerá después

    return o
end

-- Injected so the dependency-free suite can describe reading progress without
-- KOReader. Falls back to the real module when the plugin runs on a device.
function ArticleManager:setDocSettings(docsettings)
    self.docsettings = docsettings
end

function ArticleManager:getDocSettings()
    if self.docsettings ~= nil then return self.docsettings end
    local ok, docsettings = pcall(require, "docsettings")
    return ok and docsettings or nil
end

-- Raindrop documents _id as an Integer. Anything else would collapse through
-- sanitizeID into a shared name ("12345.5" and "1234.55" both yield "123455",
-- and any id without alphanumerics yields "unknown"), letting one article
-- overwrite another's offline copy and inherit its reading position.
local function offlineIdFor(raw_id)
    if type(raw_id) ~= "number" and type(raw_id) ~= "string" then return nil end
    local numeric = tonumber(raw_id)
    if not numeric then return nil end
    -- NaN and infinity must go before the floor test: math.floor(inf) == inf,
    -- and string.format("%d", inf) saturates, so every unrepresentable value
    -- would collapse onto one shared maximum-integer name.
    if numeric ~= numeric or numeric >= 2 ^ 53 or numeric < 0 then return nil end
    if numeric ~= math.floor(numeric) then return nil end
    return string.format("%d", numeric)
end

-- Resolve the offline copy: the one already on disk when there is one,
-- otherwise the deterministic name a download should create. Also reports
-- whether the resolved file is one of Gota's own annotated exports. For a
-- download, returns nil plus ANNOTATED_CONFLICT when the only name available
-- belongs to an annotated export.
local ANNOTATED_CONFLICT = "annotated_conflict"
ArticleManager.ANNOTATED_CONFLICT = ANNOTATED_CONFLICT

function ArticleManager:getOfflinePath(raindrop, for_download)
    if not raindrop then return nil end
    local safe_id = offlineIdFor(raindrop._id)
    if not safe_id then return nil end
    local dir = self.settings and self.settings:getFullDownloadPath() or nil
    if type(dir) ~= "string" or dir == "" then return nil end

    local safe_title = self:sanitizeFilename(raindrop.title or "article", 80)
    local lfs = require("libs/libkoreader-lfs")

    local existing, annotated = OfflineLibrary.find(dir, safe_id, safe_title, lfs)
    -- A download must never target one of Gota's own annotated exports: that
    -- file holds the user's notes and highlights, and the atomic rename that
    -- finalizes a transfer would destroy it. Reading it is still fine, which is
    -- why only the download path filters it out.
    if existing and not (for_download and annotated) then return existing, annotated end
    if not for_download then return nil end

    local name = OfflineLibrary.canonicalName(safe_id, safe_title)
    if not name then return nil end
    local target = (dir:gsub("/+$", "")) .. "/" .. name
    -- The canonical name may be an annotated export written before the title
    -- changed; the atomic rename would replace the user's notes with it.
    if existing == target and annotated then return nil, ANNOTATED_CONFLICT end
    return target, false
end

function ArticleManager:getOfflineState(raindrop)
    local path, annotated = self:getOfflinePath(raindrop, false)
    if not path then return nil end
    return {
        path = path,
        annotated = annotated == true,
        percent = OfflineLibrary.progress(path, self:getDocSettings()),
    }
end

function ArticleManager:listOfflineCopies()
    local dir = self.settings and self.settings:getFullDownloadPath() or nil
    if not dir then return nil, _("Error creating export directory") end
    return OfflineLibrary.list(dir, require("libs/libkoreader-lfs"), self:getDocSettings(), {
        decode_entities = util.htmlEntitiesToUtf8,
    })
end

-- Opens a kept file. No cleanup is registered: the path lives in the export
-- folder, so isManagedReaderPath rejects it and CloseDocument leaves both the
-- file and KOReader's reading-position sidecar alone.
-- options.normalize_styles must be set by the caller: only files carrying
-- third-party publisher CSS want the presentation policy. Gota's own annotated
-- exports ship a tuned stylesheet that it would flatten.
function ArticleManager:openSavedFile(path, options)
    if type(path) ~= "string" or path == "" then return false end
    options = options or {}
    return self.gota_reader:show({
        path = path,
        normalize_styles = options.normalize_styles == true,
        before_open_callback = options.before_open_callback,
        return_target = options.return_target,
    }) == true
end

function ArticleManager:openOfflineCopy(raindrop, close_all_callback, return_target)
    local state = self:getOfflineState(raindrop)
    if not state then
        self.callbacks.notify(_("The offline copy is no longer available; download it again"))
        return false
    end

    return self:openSavedFile(state.path, {
        -- An annotated export is Gota's own document, not a publisher's page.
        normalize_styles = not state.annotated,
        before_open_callback = close_all_callback,
        return_target = return_target,
    })
end

function ArticleManager:setSettings(settings)
    self.settings = settings
end

function ArticleManager:getReaderCachePath(raindrop_id)
    return DataStorage:getDataDir() .. "/cache/gota/raindrop_" ..
        self:sanitizeID(raindrop_id) .. ".html"
end

function ArticleManager:getReaderCacheDir()
    return DataStorage:getDataDir():gsub("/+$", "") .. "/cache/gota"
end

local function canonicalPath(path)
    local ffi_ok, ffiUtil = pcall(require, "ffi/util")
    if ffi_ok and ffiUtil and ffiUtil.realpath then
        return ffiUtil.realpath(path) or path
    end
    return path
end

local function splitPath(path)
    if type(path) ~= "string" then return nil, nil end
    return path:match("^(.*)/([^/]+)$")
end

local function isManagedReaderName(name)
    return type(name) == "string" and
        (name:match("^raindrop_%d+%.html$") ~= nil or
         name:match("^raindrop_%d+%.html%.part$") ~= nil or
         name:match("^raindrop_%d+%.html%.part%.decoded$") ~= nil)
end

function ArticleManager:isManagedReaderPath(path)
    if type(path) ~= "string" or path == "" or path:find("%c") then
        return false
    end
    local parent, name = splitPath(path)
    if not parent or not isManagedReaderName(name) then return false end

    local cache_dir = canonicalPath(self:getReaderCacheDir()):gsub("/+$", "")
    if canonicalPath(parent):gsub("/+$", "") ~= cache_dir then return false end

    -- If the final component already exists, reject a symlink that resolves
    -- outside Gota's cache directory even when its textual parent looks safe.
    local resolved = canonicalPath(path)
    if resolved ~= path then
        local resolved_parent, resolved_name = splitPath(resolved)
        if not resolved_parent or not isManagedReaderName(resolved_name) or
           canonicalPath(resolved_parent):gsub("/+$", "") ~= cache_dir then
            return false
        end
    end
    return true
end

function ArticleManager:cleanupManagedReaderPath(path)
    if not self:isManagedReaderPath(path) then
        return false, "path is not managed by Gota"
    end

    local lfs = require("libs/libkoreader-lfs")
    local is_part = path:match("%.part$") ~= nil
    local is_decoded = path:match("%.part%.decoded$") ~= nil
    local is_document = not is_part and not is_decoded
    local history_path = is_document and canonicalPath(path) or nil
    local paths = { path }
    if is_document then
        paths[#paths + 1] = path .. ".part"
        paths[#paths + 1] = path .. ".part.decoded"
    elseif is_part then
        paths[#paths + 1] = path .. ".decoded"
    end

    local errors = {}
    for _, candidate in ipairs(paths) do
        if lfs.attributes(candidate, "mode") ~= nil then
            local removed, remove_error = os.remove(candidate)
            if not removed then errors[#errors + 1] = tostring(remove_error or candidate) end
        end
    end

    if history_path then
        local history_ok, history_error = pcall(function()
            require("readhistory"):removeItemByPath(history_path)
        end)
        if not history_ok then
            logger.warn("ArticleManager: could not clean reader history:", history_error)
            errors[#errors + 1] = tostring(history_error)
        end
    end

    if #errors > 0 then return false, table.concat(errors, "; ") end
    return true
end

-- keep_paths lists documents that are open or about to be opened; their
-- transfer siblings are kept too.
function ArticleManager:cleanupOrphanReaderFiles(keep_paths)
    local lfs = require("libs/libkoreader-lfs")
    local cache_dir = self:getReaderCacheDir()
    if lfs.attributes(cache_dir, "mode") ~= "directory" then return 0, {} end

    local iterator_ok, iterator_or_error, directory_state = pcall(lfs.dir, cache_dir)
    if not iterator_ok then return 0, { tostring(iterator_or_error) } end
    if type(iterator_or_error) ~= "function" then
        return 0, { "could not enumerate Gota reader cache" }
    end

    local keep = {}
    for _, path in ipairs(type(keep_paths) == "table" and keep_paths or {}) do
        if type(path) == "string" then keep[canonicalPath(path)] = true end
    end
    local removed_count, warnings = 0, {}
    for name in iterator_or_error, directory_state do
        if isManagedReaderName(name) then
            local path = cache_dir .. "/" .. name
            local document_path = path:gsub("%.part%.decoded$", ""):gsub("%.part$", "")
            if not keep[canonicalPath(document_path)] then
                local cleaned, clean_error = self:cleanupManagedReaderPath(path)
                if cleaned then
                    removed_count = removed_count + 1
                else
                    warnings[#warnings + 1] = tostring(clean_error)
                end
            end
        end
    end
    return removed_count, warnings
end

-- Keep Raindrop's cache metadata separate from the result of downloading the
-- permanent-copy HTML. The API returns those through different endpoints.
function ArticleManager:getCacheState(raindrop)
    local cache = raindrop and raindrop.cache or nil
    local tracked = raindrop and raindrop[CACHE_STATE_FIELD] or nil
    return {
        metadata_available = cache ~= nil and cache.status == "ready",
        html_loaded = cache ~= nil and hasContent(cache.text),
        download_error = tracked and tracked.download_error or nil,
    }
end

function ArticleManager:setCacheDownloadState(raindrop, download_error)
    if not raindrop then
        return
    end
    local state = self:getCacheState(raindrop)
    state.download_error = download_error
    raindrop[CACHE_STATE_FIELD] = state
end

-- ========== ARTICLE CONTENT LOADING ==========

-- Carga el contenido completo de un artículo con caché
function ArticleManager:loadFullArticle(raindrop)
    if type(raindrop) ~= "table" then
        return raindrop, _("Invalid article data")
    end
    if raindrop[FULL_ITEM_FIELD] then
        return raindrop, nil
    end

    -- Detach even on an API failure so subsequent cache loading cannot mutate a
    -- list response held by gota_api's five-minute response cache.
    local detached_fallback = raindrop[DETACHED_FIELD] and raindrop or copyRaindrop(raindrop)

    self.callbacks.showProgress(_("Loading full content..."))
    local full_raindrop, err = self.api:getRaindrop(raindrop._id)
    self.callbacks.hideProgress()

    if full_raindrop and full_raindrop.item then
        local detached = copyRaindrop(full_raindrop.item)
        detached[FULL_ITEM_FIELD] = true
        self:setCacheDownloadState(detached, nil)
        return detached, nil
    end

    return detached_fallback, err
end

-- Carga el contenido del caché si no está presente
function ArticleManager:loadCacheContent(raindrop, options)
    if type(raindrop) ~= "table" then
        return raindrop, _("Invalid article data")
    end
    options = type(options) == "table" and options or {}
    if not raindrop[DETACHED_FIELD] then
        raindrop = copyRaindrop(raindrop)
    end
    local state = self:getCacheState(raindrop)

    -- Si ya tiene HTML cargado o no hay metadatos disponibles, no descargar.
    if state.html_loaded then
        self:setCacheDownloadState(raindrop, nil)
        return raindrop, nil
    end
    if state.download_error and not options.retry then
        logger.dbg("ArticleManager: Caché no reintentado automáticamente tras un error")
        return raindrop, state.download_error
    end
    if not state.metadata_available then
        local status = raindrop and raindrop.cache and raindrop.cache.status or "missing"
        logger.dbg("ArticleManager: Caché no está listo, status:", status)
        self:setCacheDownloadState(raindrop, nil)
        return raindrop, _("The web copy is not available")
    end

    local max_bytes = self.settings and self.settings:getMaxCacheMemoryBytes() or 16 * 1024 * 1024
    local fits, size_error = cacheFitsLimit(raindrop, max_bytes)
    if not fits then
        self:setCacheDownloadState(raindrop, size_error)
        return raindrop, size_error
    end

    self.callbacks.showProgress(_("Loading web copy text..."))
    local cache_content, err = self.api:getRaindropCache(raindrop._id, max_bytes)
    self.callbacks.hideProgress()

    local load_error
    if hasContent(cache_content) then
        raindrop.cache.text = cache_content
        self:setCacheDownloadState(raindrop, nil)
        logger.dbg("ArticleManager: Contenido HTML cargado, longitud:", #cache_content)
    else
        load_error = err or _("Empty server response")
        raindrop.cache.text = nil
        self:setCacheDownloadState(raindrop, load_error)
        logger.warn("ArticleManager: No se pudo cargar caché:", load_error)
    end

    return raindrop, load_error
end

-- Verifica si un artículo tiene caché disponible
function ArticleManager:hasValidCache(raindrop)
    return self:getCacheState(raindrop).html_loaded
end

-- ========== ARTICLE RELOADING ==========

function ArticleManager:reloadArticle(raindrop_id, on_success_callback)
    self.callbacks.showProgress(_("Reloading article..."))
    -- Reload is explicit user intent: bypass the API metadata cache.
    local full_raindrop, err = self.api:getRaindrop(raindrop_id, true)

    local raindrop = full_raindrop and full_raindrop.item and
        copyRaindrop(full_raindrop.item) or nil
    if raindrop then
        raindrop[FULL_ITEM_FIELD] = true
        self:setCacheDownloadState(raindrop, nil)
    end
    self.callbacks.hideProgress()

    if raindrop then
        if not self:getCacheState(raindrop).metadata_available then
            self.callbacks.notify(_("The article does not yet have a web copy available"))
        end
        on_success_callback(raindrop)
    else
        self.callbacks.notify(_("Error reloading article: ") .. (err or _("Unknown error")))
    end
end

-- ========== OPEN IN READER ==========

function ArticleManager:openInReader(raindrop, close_all_callback, return_target)
    if not self:getCacheState(raindrop).metadata_available then
        self.callbacks.notify(_("No content available"))
        return false
    end

    local filename = self:getReaderCachePath(raindrop._id)
    -- Never replace a file CREngine currently has open: the reader still holds
    -- the old document while a later CloseDocument can remove the replacement.
    if self.gota_reader and type(self.gota_reader.isDocumentOpen) == "function" and
       self.gota_reader:isDocumentOpen(filename) then
        self.callbacks.notify(_("This article is already open in the reader"))
        return false
    end

    -- Reader documents are transient cache files. Keeping them out of the
    -- export directory prevents an open action from overwriting a saved HTML.
    local html_dir = DataStorage:getDataDir() .. "/cache/gota"
    local lfs = require("libs/libkoreader-lfs")
    local path_ok, path_error = ensureDirectory(html_dir, lfs)
    if not path_ok then
        self.callbacks.notify(_("Error creating temporary reader directory") ..
            (path_error and (": " .. tostring(path_error)) or ""))
        return false
    end

    local max_bytes = self.settings and self.settings:getMaxCacheFileBytes() or 128 * 1024 * 1024
    local fits, size_error = cacheFitsLimit(raindrop, max_bytes)
    if not fits then
        self.callbacks.notify(size_error)
        return false
    end
    os.remove(filename)
    -- Deliberately not "Downloading": this copy is temporary and is removed on
    -- close, so the wording must not suggest a file kept in the export folder.
    self.callbacks.showProgress(_("Preparing article..."))
    local downloaded_path, download_error = self.api:downloadRaindropCache(
        raindrop._id, filename, max_bytes)
    self.callbacks.hideProgress()
    if not downloaded_path then
        self.callbacks.notify(_("Could not download article for reader: ") ..
            (download_error or _("unknown error")))
        return false
    end

    -- Usar GotaReader para abrir
    local opened = self.gota_reader:show({
        path = filename,
        -- Publisher font sizes in Raindrop web copies are bounded before the
        -- first render. The downloaded file itself stays untouched.
        normalize_styles = true,
        before_open_callback = close_all_callback,
        return_target = return_target,
    }) == true

    if opened then
        -- CREngine reads from disk; do not retain a second multi-megabyte copy
        -- in callbacks while the reader is active on memory-constrained devices.
        if raindrop.cache then raindrop.cache.text = nil end
    else
        os.remove(filename)
    end
    return opened
end

-- ========== FILENAME SANITIZATION ==========

-- Sanitiza el nombre de archivo preservando legibilidad
function ArticleManager:sanitizeFilename(title, max_length)
    max_length = max_length or 80

    if not title or title == "" then
        return "untitled"
    end

    if self.content_processor and self.content_processor.ensureUTF8 then
        title = self.content_processor:ensureUTF8(title)
    else
        title = tostring(title)
    end

    -- Prefer KOReader's filesystem-aware sanitizer when available. It keeps
    -- valid UTF-8 and avoids VFAT/Windows-reserved filename characters.
    if util.getSafeFilename then
        local path = self.settings and self.settings:getFullDownloadPath() or nil
        local safe = util.getSafeFilename(title, path, max_length)
        safe = safe and safe:gsub("^[%.%s]+", ""):gsub("[%.%s]+$", "") or ""
        return safe ~= "" and safe or "untitled"
    end

    -- Compatibility fallback for older KOReader releases.
    title = title:gsub("%s+", " ")
    title = title:gsub("^%s+", "")
    title = title:gsub("%s+$", "")

    title = title:gsub("[%z\1-\31\127]", "")
    title = title:gsub("[\\/:*?\"<>|]", "_")

    -- 3. Convertir espacios a guión bajo
    title = title:gsub(" ", "_")

    -- 4. Reducir símbolos consecutivos
    title = title:gsub("%.%.+", ".")
    title = title:gsub("%-%-+", "-")
    title = title:gsub("__+", "_")

    -- 5. Remover símbolos al inicio/final
    title = title:gsub("^[%.%-_]+", "")
    title = title:gsub("[%.%-_]+$", "")

    -- 6. Truncar sin cortar una secuencia UTF-8
    if #title > max_length then
        title = truncateUTF8ByBytes(title, max_length)
        -- Buscar último separador para no cortar en medio de palabra
        local last_sep = title:match(".*[_%-]")
        if last_sep and #last_sep > max_length * 0.7 then
            title = last_sep:sub(1, -2)
        end
    end

    title = title:gsub("^[%.%-_]+", ""):gsub("[%.%-_]+$", "")

    return title ~= "" and title or "untitled"
end

-- Sanitiza el ID del raindrop
function ArticleManager:sanitizeID(id)
    if not id then return "unknown" end

    -- Convertir a string si es número
    id = tostring(id)

    -- Remover caracteres de path traversal
    id = id:gsub("%.%.", "")
    id = id:gsub("/", "_")
    id = id:gsub("\\", "_")

    -- Solo alfanuméricos y guiones
    id = id:gsub("[^%w%-]", "")

    return id ~= "" and id or "unknown"
end

-- Genera un nombre de archivo único para evitar colisiones
function ArticleManager:getUniqueFilename(dir, id, title, extension)
    extension = extension or ".html"

    -- Asegurar que dir termine en /
    if not dir:match("/$") then
        dir = dir .. "/"
    end

    local base = dir .. id .. "_" .. title
    local filename = base .. extension
    local counter = 1

    local lfs = require("libs/libkoreader-lfs")
    while lfs.attributes(filename, "mode") ~= nil do
        filename = string.format("%s_%d%s", base, counter, extension)
        counter = counter + 1

        -- Prevenir bucle infinito
        if counter > 999 then
            filename = string.format("%s_%d%s", base, os.time(), extension)
            logger.warn("ArticleManager: Demasiadas colisiones, usando timestamp")
            break
        end
    end

    return filename
end

-- ========== DOWNLOAD HTML ==========

function ArticleManager:downloadHTML(raindrop)
    if not self:getCacheState(raindrop).metadata_available then
        self.callbacks.notify(_("No content available to download"))
        return nil
    end

    -- Usar el mismo directorio configurado
    local html_dir = self.settings:getFullDownloadPath()
    local lfs = require("libs/libkoreader-lfs")

    -- Crear directorio si no existe
    local path_ok = ensureDirectory(html_dir, lfs)
    if not path_ok then
        self.callbacks.notify(_("Error creating export directory"))
        return nil
    end

    -- Deterministic path, reusing an existing copy when there is one. A stable
    -- path is what lets KOReader keep the reading position across downloads,
    -- and it stops repeated saves from piling up numbered duplicates.
    local filename, path_error = self:getOfflinePath(raindrop, true)
    if path_error == ANNOTATED_CONFLICT then
        self.callbacks.notify(_("An export with notes already uses this file name. Rename or move it to save the original copy."))
        return nil
    end
    if not filename then
        -- The directory check above already passed; the article itself lacks a
        -- usable identifier.
        self.callbacks.notify(_("This article cannot be saved: invalid identifier"))
        return nil
    end

    -- Finalizing with os.rename over an open document leaves the reader on the
    -- previous inode and then stores a position measured against the old DOM.
    if self.gota_reader and type(self.gota_reader.isDocumentOpen) == "function" and
       self.gota_reader:isDocumentOpen(filename) then
        self.callbacks.notify(_("Close this article before updating its offline copy"))
        return nil
    end

    local max_bytes = self.settings:getMaxCacheFileBytes()
    local fits, size_error = cacheFitsLimit(raindrop, max_bytes)
    if not fits then self.callbacks.notify(size_error) return nil end
    self.callbacks.showProgress(_("Saving permanent copy..."))
    local downloaded, write_err = self.api:downloadRaindropCache(raindrop._id, filename, max_bytes)
    self.callbacks.hideProgress()
    if not downloaded then
        self.callbacks.notify(_("Error writing file: ") .. (write_err or _("unknown error")))
        return nil
    end

    logger.dbg("ArticleManager: HTML saved successfully:", filename)
    return filename
end

-- ========== DOWNLOAD HTML WITH NOTES & HIGHLIGHTS ==========

function ArticleManager:downloadHTMLWithNotes(raindrop)
    -- Verificar que existan notes o highlights para descargar
    local has_notes = raindrop and raindrop.note and raindrop.note ~= ""
    local has_highlights = raindrop and type(raindrop.highlights) == "table" and
        #raindrop.highlights > 0

    if not raindrop or (not has_notes and not has_highlights) then
        self.callbacks.notify(_("No notes or highlights available to download"))
        return nil
    end

    if self:getCacheState(raindrop).metadata_available and not self:hasValidCache(raindrop) then
        raindrop = self:loadCacheContent(raindrop)
    end

    -- Usar el mismo directorio configurado
    local html_dir = self.settings:getFullDownloadPath()
    local lfs = require("libs/libkoreader-lfs")

    -- Crear directorio si no existe
    local path_ok = ensureDirectory(html_dir, lfs)
    if not path_ok then
        self.callbacks.notify(_("Error creating export directory"))
        return nil
    end

    -- Sanitizar nombre de archivo de forma segura
    local safe_title = self:sanitizeFilename(raindrop.title or "article", 80)
    local safe_id = self:sanitizeID(raindrop._id)

    -- Generar nombre único con sufijo "_notes" para distinguir
    local filename = self:getUniqueFilename(html_dir, safe_id, safe_title .. "_notes", ".html")

    -- Generar HTML usando el procesador con notas y highlights
    local html = self.content_processor:createReaderHTMLWithNotes(raindrop)

    -- Guardar archivo sin dejar una copia parcial ante un error de escritura
    local write_ok, write_err = writeFileAtomically(filename, html)
    if not write_ok then
        self.callbacks.notify(_("Error writing file: ") .. (write_err or _("unknown error")))
        return nil
    end

    logger.dbg("ArticleManager: HTML with notes saved successfully:", filename)
    return filename
end

return ArticleManager
