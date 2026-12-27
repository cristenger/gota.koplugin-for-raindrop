-- Dependency-free regression tests for the parts of Gota that can run outside
-- KOReader. Run from gota.koplugin with: lua tests/run.lua

package.path = "./?.lua;" .. package.path

local function noop() end
local logger = setmetatable({}, { __index = function() return noop end })

package.preload["logger"] = function() return logger end
package.preload["gettext"] = function() return function(value) return value end end
package.preload["util"] = function()
    local html_entities = {
        amp = "&",
        apos = "'",
        gt = ">",
        lt = "<",
        quot = '"',
    }

    local function decodeNumericEntity(number, base, original)
        local value = tonumber(number, base)
        if value and value >= 0 and value <= 127 then
            return string.char(value)
        end
        return original
    end

    return {
        makePath = function() return true end,
        -- Mirrors KOReader's util.getSafeFilename on a non-VFAT filesystem:
        -- only "/" is replaced, and spaces are PRESERVED. Without this the
        -- suite would only ever exercise Gota's legacy fallback branch, which
        -- turns every space into "_" and never runs on a real device.
        getSafeFilename = function(str, _, limit)
            str = tostring(str or ""):gsub("\r?\n", " "):gsub("\t", " ")
            if limit then str = str:sub(1, limit) end
            return (str:gsub("/", "_"))
        end,
        htmlEscape = function(value)
            return tostring(value or "")
                :gsub("&", "&amp;")
                :gsub("<", "&lt;")
                :gsub(">", "&gt;")
                :gsub('"', "&quot;")
        end,
        htmlEntitiesToUtf8 = function(value)
            value = tostring(value or "")
            value = value:gsub("&#[xX]([%x]+);", function(number)
                return decodeNumericEntity(number, 16, "&#x" .. number .. ";")
            end)
            value = value:gsub("&#(%d+);", function(number)
                return decodeNumericEntity(number, 10, "&#" .. number .. ";")
            end)
            return (value:gsub("&([%a]+);", function(name)
                return html_entities[name] or "&" .. name .. ";"
            end))
        end,
        htmlToPlainTextIfHtml = function(value) return value end,
        stringLower = function(value)
            return value:gsub("É", "é"):lower()
        end,
    }
end
package.preload["datastorage"] = function()
    return {
        getDataDir = function() return "/tmp" end,
        getSettingsDir = function() return "/tmp" end,
    }
end
package.preload["libs/libkoreader-lfs"] = function()
    return { attributes = function() return nil end }
end
package.preload["ui/uimanager"] = function()
    return {
        close = noop,
        forceRePaint = noop,
        nextTick = function(_, callback) callback() end,
        scheduleIn = function(_, _, callback) callback() end,
        show = noop,
    }
end
package.preload["ui/widget/menu"] = function()
    return { new = function(_, options)
        options.switchItemTable = function(self, new_title, new_items, itemnumber, itemmatch)
            self.switch_call = { new_title, new_items, itemnumber, itemmatch }
        end
        return options
    end }
end
package.preload["ui/widget/inputdialog"] = function() return { new = function(_, value) return value end } end
-- TextViewer only builds rows passed as buttons_table (KOReader textviewer.lua
-- init); an unknown "buttons" option is silently dropped there, so reject it.
package.preload["ui/widget/textviewer"] = function() return { new = function(_, value)
    if value.buttons ~= nil then error("TextViewer ignores 'buttons'; use 'buttons_table'") end
    return value
end } end
package.preload["ui/network/manager"] = function()
    return { runWhenOnline = function(_, callback) callback() end }
end
package.preload["device"] = function()
    return { screen = { getWidth = function() return 600 end, getHeight = function() return 800 end } }
end
local http = { PROXY = nil, request = function(request)
    return require("ssl.https").request(request)
end }
package.preload["socket.http"] = function() return http end
package.preload["ssl.https"] = function()
    return { request = noop, tcp = function() return function() return {} end end }
end
package.preload["ltn12"] = function()
    return { source = { string = function(value) return value end } }
end
package.preload["socket"] = function() return { sleep = noop } end
package.preload["socketutil"] = function()
    return {
        FILE_BLOCK_TIMEOUT = 1,
        FILE_TOTAL_TIMEOUT = 1,
        LARGE_BLOCK_TIMEOUT = 1,
        LARGE_TOTAL_TIMEOUT = 1,
        reset_timeout = noop,
        set_timeout = noop,
        table_sink = function(target)
            return function(chunk)
                if chunk then target[#target + 1] = chunk end
                return 1
            end
        end,
        file_sink = function(file)
            return function(chunk)
                if chunk then return file:write(chunk) end
                return 1
            end
        end,
    }
end
package.preload["json"] = function()
    local function encode(value)
        if type(value) == "boolean" or type(value) == "number" then return tostring(value) end
        if type(value) == "string" then return '"' .. value:gsub('\\', '\\\\'):gsub('"', '\\"') .. '"' end
        if type(value) == "table" then
            local is_array = #value > 0 or next(value) == nil
            local parts = {}
            if is_array then
                for _, item in ipairs(value) do parts[#parts + 1] = encode(item) end
                return "[" .. table.concat(parts, ",") .. "]"
            end
            for key, item in pairs(value) do parts[#parts + 1] = encode(key) .. ":" .. encode(item) end
            table.sort(parts)
            return "{" .. table.concat(parts, ",") .. "}"
        end
        error("unsupported JSON value")
    end
    return {
        encode = encode,
        decode = function(payload)
            if payload == '{"ok":true}' then return { ok = true } end
            if payload == '{"errorMessage":"bad token"}' then
                return { errorMessage = "bad token" }
            end
            if payload == '{"result":false,"errorMessage":"rejected"}' then
                return { result = false, errorMessage = "rejected" }
            end
            error("malformed JSON")
        end,
    }
end

local total = 0
local failed = 0

local function test(name, callback)
    total = total + 1
    local ok, err = pcall(callback)
    if ok then
        io.write("ok ", total, " - ", name, "\n")
    else
        failed = failed + 1
        io.write("not ok ", total, " - ", name, "\n  ", tostring(err), "\n")
    end
end

local function equal(actual, expected, label)
    if actual ~= expected then
        error(string.format("%s: expected %q, got %q", label or "value", tostring(expected), tostring(actual)), 2)
    end
end

local function truthy(value, label)
    if not value then error((label or "value") .. " should be truthy", 2) end
end

local function contains(value, expected, label)
    if type(value) ~= "string" or not value:find(expected, 1, true) then
        error(string.format("%s: %q not found in %q", label or "value", expected, tostring(value)), 2)
    end
end

local function hexBytes(value)
    return (value:gsub("%x%x", function(pair)
        return string.char(tonumber(pair, 16))
    end))
end

local ContentProcessor = require("gota_content_processor")

test("UTF-8 sanitizer preserves valid multilingual text", function()
    local source = "café, español, 漢字, 😀, e\204\129"
    local cleaned, replaced, had_bom = ContentProcessor.sanitizeUTF8(source)
    equal(cleaned, source, "cleaned text")
    equal(replaced, false, "replacement flag")
    equal(had_bom, false, "BOM flag")
end)

test("UTF-8 sanitizer removes BOM", function()
    local cleaned, replaced, had_bom = ContentProcessor.sanitizeUTF8("\239\187\191hola")
    equal(cleaned, "hola", "cleaned text")
    equal(replaced, false, "replacement flag")
    equal(had_bom, true, "BOM flag")
end)

test("UTF-8 sanitizer replaces malformed scalar sequences", function()
    local replacement = "\239\191\189"
    local source = "A\192\175B\237\160\128C\244\144\128\128D\226\130"
    local cleaned, replaced = ContentProcessor.sanitizeUTF8(source)
    equal(cleaned, "A" .. replacement .. "B" .. replacement .. "C" .. replacement .. "D" .. replacement)
    equal(replaced, true, "replacement flag")
end)

test("e-ink HTML cleaning removes active elements and preserves preformatted text", function()
    local processor = ContentProcessor:new()
    local cleaned = processor:cleanHTMLForEink(
        "<SCRIPT>alert(1)</SCRIPT><PRE>line 1\n    line 2</PRE>"
    )
    equal(cleaned:find("alert", 1, true), nil, "script content")
    contains(cleaned, "<PRE>line 1\n    line 2</PRE>", "preformatted content")
end)

test("plain text removes hidden page code inside an article", function()
    local processor = ContentProcessor:new()
    local plain = processor:htmlToText([[
        <article>
            <h1>VISIBLE_TITLE</h1>
            <ScRiPt type="module">GOTA_SCRIPT_JUNK</sCrIpT>
            <STYLE media="screen">GOTA_STYLE_JUNK</STYLE>
            <template>GOTA_TEMPLATE_JUNK</template>
            <svg><text>GOTA_SVG_JUNK</text></svg>
            <iframe>GOTA_IFRAME_JUNK</iframe>
            <object>GOTA_OBJECT_JUNK</object>
            <!-- GOTA_COMMENT_JUNK -->
            <p>VISIBLE_BODY</p>
        </article>
    ]])

    contains(plain, "VISIBLE_TITLE", "article title")
    contains(plain, "VISIBLE_BODY", "article body")
    for _, marker in ipairs({
        "GOTA_SCRIPT_JUNK",
        "GOTA_STYLE_JUNK",
        "GOTA_TEMPLATE_JUNK",
        "GOTA_SVG_JUNK",
        "GOTA_IFRAME_JUNK",
        "GOTA_OBJECT_JUNK",
        "GOTA_COMMENT_JUNK",
    }) do
        equal(plain:find(marker, 1, true), nil, marker)
    end
end)

test("plain text preserves code and escaped tag examples", function()
    local processor = ContentProcessor:new()
    local plain = processor:htmlToText([[
        <article>
            <pre><code>if (x &lt; 2) { return "&lt;style&gt;"; }</code></pre>
            <p>VISIBLE_PROSE</p>
        </article>
    ]])

    contains(plain, "if (x < 2)", "code content")
    contains(plain, "<style>", "escaped tag example")
    contains(plain, "VISIBLE_PROSE", "article prose")
end)

test("plain text sanitizes documents without article or main", function()
    local processor = ContentProcessor:new()
    local plain = processor:htmlToText([[
        <body>
            <script>GOTA_SCRIPT_JUNK</script>
            <style>GOTA_STYLE_JUNK</style>
            <template>GOTA_TEMPLATE_JUNK</template>
            <p>VISIBLE_DOCUMENT_BODY</p>
        </body>
    ]])

    contains(plain, "VISIBLE_DOCUMENT_BODY", "document body")
    equal(plain:find("GOTA_SCRIPT_JUNK", 1, true), nil, "script content")
    equal(plain:find("GOTA_STYLE_JUNK", 1, true), nil, "style content")
    equal(plain:find("GOTA_TEMPLATE_JUNK", 1, true), nil, "template content")
end)

test("plain text selects an article smaller than the page shell", function()
    local processor = ContentProcessor:new()
    local shell = string.rep("<p>SHELL_CHROME_WITH_VISIBLE_TEXT</p>", 150)
    local plain = processor:htmlToText(
        "<body><section>" .. shell .. "</section>" ..
        "<ARTICLE><p>ARTICLE_BODY</p></ARTICLE></body>"
    )

    contains(plain, "ARTICLE_BODY", "article body")
    equal(plain:find("SHELL_CHROME_WITH_VISIBLE_TEXT", 1, true), nil, "page shell")
end)

test("plain text chooses the largest visible article", function()
    local processor = ContentProcessor:new()
    local plain = processor:htmlToText([[
        <article><p>SHORT_TEASER</p></article>
        <article><h1>FULL_ARTICLE_TITLE</h1><p>FULL_ARTICLE_BODY_WITH_MORE_TEXT</p></article>
    ]])

    contains(plain, "FULL_ARTICLE_TITLE", "selected article title")
    contains(plain, "FULL_ARTICLE_BODY_WITH_MORE_TEXT", "selected article body")
    equal(plain:find("SHORT_TEASER", 1, true), nil, "short article")
end)

test("plain text falls back to main when no article exists", function()
    local processor = ContentProcessor:new()
    local plain = processor:htmlToText([[
        <body>
            <aside>OUTSIDE_MAIN_CHROME_WITH_VISIBLE_TEXT</aside>
            <MaIn><p>MAIN_ARTICLE_BODY</p></MaIn>
        </body>
    ]])

    contains(plain, "MAIN_ARTICLE_BODY", "main body")
    equal(plain:find("OUTSIDE_MAIN_CHROME_WITH_VISIBLE_TEXT", 1, true), nil, "outside main")
end)

test("plain text decodes numeric HTML entities after stripping tags", function()
    local processor = ContentProcessor:new()
    local plain = processor:htmlToText(
        "<article><p>It&#39;s &#x27;safe&#x27; to show &lt;style&gt;.</p></article>"
    )

    contains(plain, "It's 'safe' to show <style>.", "decoded entities")
end)

test("generated notes HTML escapes metadata and constrains highlight colors", function()
    local processor = ContentProcessor:new()
    local html = processor:createReaderHTMLWithNotes({
        title = "<unsafe>",
        note = "one\ntwo",
        highlights = {
            { text = "<mark>", color = 'yellow\" onclick=\"bad' },
        },
    })
    contains(html, "&lt;unsafe&gt;", "escaped title")
    contains(html, "one<br/>two", "multiline note")
    contains(html, 'class="highlight highlight-yellow"', "safe color class")
    equal(html:find("onclick", 1, true), nil, "injected attribute")
end)

test("annotated export turns adversarial remote markup into escaped text", function()
    local processor = ContentProcessor:new()
    local malformed = "safe \192\175 RTL مرحبا"
    local html = processor:createReaderHTMLWithNotes({
        title = "Title <unsafe>",
        domain = "example.test",
        link = "javascript:alert(1)\nnext",
        note = '<note & "quoted">',
        cache = { text = [[
            <body onclick="bad"><script>alert(1)</script><style>.x{display:none}</style>
            <iframe src="data:text/html,bad">frame</iframe><object>object</object>
            <svg onload="bad"><text>svg</text></svg><math><mi>x</mi></math>
            <p>Hello <img src=x onerror=bad> &amp; goodbye</p><!-- comment -->
        ]] .. malformed .. "</body>" },
        highlights = {{ text = "<mark>&", note = "one\ntwo", color = "blue" }},
    })
    equal(html:find("<script", 1, true), nil, "remote script tag")
    equal(html:find("<iframe", 1, true), nil, "remote iframe tag")
    equal(html:find("<svg", 1, true), nil, "remote SVG tag")
    equal(html:find("onerror", 1, true), nil, "remote attribute")
    equal(html:find('href="javascript:', 1, true), nil, "unsafe href")
    contains(html, "Hello", "article text")
    contains(html, "&amp; goodbye", "escaped article text")
    contains(html, "&lt;note &amp; &quot;quoted&quot;&gt;", "escaped note")
    contains(html, "&lt;mark&gt;&amp;", "escaped highlight")
    contains(html, "javascript:alert(1)", "URL rendered as text")
    contains(html, "\239\191\189", "malformed UTF-8 replaced")
    contains(html, "</body>", "closed body")
    contains(html, "</html>", "closed document")
end)

test("plain-text highlights cover every documented Raindrop color", function()
    local processor = ContentProcessor:new()
    local content = processor:formatHighlights({
        title = "Colors",
        highlights = {
            { text = "brown", color = "brown" },
            { text = "gray", color = "gray" },
            { text = "indigo", color = "indigo" },
            { text = "teal", color = "teal" },
        },
    })
    contains(content, "[Brown]", "brown")
    contains(content, "[Gray]", "gray")
    contains(content, "[Indigo]", "indigo")
    contains(content, "[Teal]", "teal")
end)

local ReaderStyles = require("gota_reader_styles")

test("full-reader CSS uses a bounded rem scale", function()
    local css = ReaderStyles.build(nil, {})
    contains(css, "font-size: 1rem !important", "body scale")
    contains(css, "h1 { font-size: 1.6rem !important; }", "h1 scale")
    contains(css, "h2 { font-size: 1.4rem !important; }", "h2 scale")
    contains(css, "h3 { font-size: 1.25rem !important; }", "h3 scale")
    contains(css, "h4, h5, h6 { font-size: 1.1rem !important; }", "h4-h6 scale")
    contains(css, "font-size: 0.9rem !important", "small/table/code scale")
    contains(css, "font-size: 0.8rem !important", "sub/sup scale")
    -- KOReader owns absolute sizing, typeface and colors; Gota only scales.
    equal(css:find("px", 1, true), nil, "absolute pixel size")
    equal(css:find("font-family", 1, true), nil, "typeface override")
    equal(css:find("http", 1, true), nil, "remote reference")
    equal(css:find("color:", 1, true), nil, "color override")
end)

test("full-reader CSS neutralizes inherited sizes before the semantic scale", function()
    local css = ReaderStyles.build(nil, {})
    local universal = css:find("* {\n    font-size: inherit !important;\n}", 1, true)
    truthy(universal, "universal reset present")
    truthy(css:find("h1 { font-size", 1, true) > universal, "reset precedes headings")
end)

test("full-reader CSS preserves code and media presentation", function()
    local css = ReaderStyles.build(nil, {})
    -- Compare exact tag names: a substring check would match "pre" inside the
    -- word "presentation" in the leading comment.
    local selector = css:match("%*/%s*\n([^{]+)%s*{%s*\n?%s*display: none !important;")
    truthy(selector, "hidden element list")
    local hidden = {}
    local hidden_count = 0
    for tag in selector:gmatch("%a+") do
        hidden[tag] = true
        hidden_count = hidden_count + 1
    end
    equal(hidden_count, 14, "hidden element count")

    for _, tag in ipairs({ "nav", "form", "iframe", "object", "script", "button" }) do
        equal(hidden[tag], true, "hidden " .. tag)
    end
    -- Editorial containers must survive: hiding them would lose article text.
    for _, tag in ipairs({ "pre", "code", "table", "img", "header", "footer",
                           "aside", "figure", "svg", "blockquote" }) do
        equal(hidden[tag], nil, "visible " .. tag)
    end
    -- Exactly one display:none rule, so nothing else can hide content.
    local _, rules = css:gsub("display: none", "")
    equal(rules, 1, "single hiding rule")
    contains(css, "max-width: 100% !important", "image fit")
end)

test("full-reader CSS appends user tweaks last", function()
    local css = ReaderStyles.build("p { -gota-user-marker: 1; }", {})
    local user = css:find("-gota-user-marker", 1, true)
    truthy(user, "user CSS present")
    truthy(user > css:find("font-size: 0.8rem", 1, true), "user CSS after Gota CSS")
    -- Whitespace-only tweak text must not append an empty trailing block.
    equal(ReaderStyles.build("   \n\t ", {}), ReaderStyles.build(nil, {}), "blank user CSS")
    equal(ReaderStyles.build({}, {}), ReaderStyles.build(nil, {}), "non-string user CSS")
end)

test("active KOReader font-size tweaks suppress Gota font sizing", function()
    for _, tweak_id in ipairs({ "font_size_all_inherit", "font_size_most_reset" }) do
        local styletweak = {
            enabled = true,
            isTweakEnabled = function(_, id)
                -- Mirrors KOReader's two return values (enabled, globally_enabled).
                return id == tweak_id, false
            end,
        }
        equal(ReaderStyles.hasActiveFontSizeTweak(styletweak), true, "detected " .. tweak_id)
    end

    local skipped = ReaderStyles.build("p { -gota-user-marker: 1; }",
        { skip_font_normalization = true })
    equal(skipped:find("h1 { font-size", 1, true), nil, "no heading scale")
    equal(skipped:find("font-size: 1rem", 1, true), nil, "no body scale")
    -- Cleanup and media rules are independent of the font-size policy.
    contains(skipped, "display: none !important", "cleanup retained")
    contains(skipped, "max-width: 100% !important", "image fit retained")
    contains(skipped, "-gota-user-marker", "user CSS retained")
end)

test("disabled or broken style-tweak objects are contained", function()
    equal(ReaderStyles.hasActiveFontSizeTweak(nil), false, "missing object")
    equal(ReaderStyles.hasActiveFontSizeTweak("styletweak"), false, "non-table object")
    equal(ReaderStyles.hasActiveFontSizeTweak({}), false, "missing method")
    equal(ReaderStyles.hasActiveFontSizeTweak({
        enabled = false,
        isTweakEnabled = function() return true end,
    }), false, "globally disabled tweaks")
    equal(ReaderStyles.hasActiveFontSizeTweak({
        enabled = true,
        isTweakEnabled = function() error("no tweak table") end,
    }), false, "throwing lookup")
    equal(ReaderStyles.hasActiveFontSizeTweak({
        enabled = true,
        isTweakEnabled = function() return false end,
    }), false, "no font-size tweak active")
end)

local OfflineLibrary = require("gota_offline_library")

-- Doubles for the offline library. `entries` maps a file name to its
-- modification time; the iterator also yields "." and ".." like real lfs.dir.
local function offlineLfs(dir, entries)
    return {
        attributes = function(path, field)
            local parent, name = path:match("^(.*)/([^/]+)$")
            if parent ~= dir or entries[name] == nil then return nil end
            if field == "mode" then return "file" end
            if field == "modification" then return entries[name] end
            return nil
        end,
        dir = function(target)
            if target ~= dir then error("unexpected directory: " .. tostring(target)) end
            local names = { ".", ".." }
            for name in pairs(entries) do names[#names + 1] = name end
            table.sort(names)
            local index = 0
            return function()
                index = index + 1
                return names[index]
            end
        end,
    }
end

-- Mirrors the read-only DocSettings API: findSidecarFile is a method taking the
-- document path, openSettingsFile is a plain function taking the sidecar path.
-- DocSettings:open() is deliberately NOT used: it dofile()s every candidate and
-- os.remove()s the ones it judges invalid.
local function offlineDocSettings(percent, options)
    options = options or {}
    local sidecars = options.sidecars or { ["/tmp/a.html"] = "/tmp/a.sdr/metadata.html.lua" }
    return {
        findSidecarFile = function(_, doc_path)
            if options.throws_find then error("no sidecar access") end
            return sidecars[doc_path]
        end,
        openSettingsFile = function(sidecar_file)
            if options.throws_open then error("cannot open settings") end
            if options.expect_sidecar then
                equal(sidecar_file, options.expect_sidecar, "sidecar of the requested document")
            end
            return {
                readSetting = function(_, key)
                    if options.throws_read then error("cannot read setting") end
                    if key == "percent_finished" then return percent end
                    return nil
                end,
            }
        end,
    }
end

test("offline progress is read for the requested document only", function()
    local docsettings = offlineDocSettings(0.43, {
        sidecars = {
            ["/tmp/wanted.html"] = "/tmp/wanted.sdr/metadata.html.lua",
            ["/tmp/other.html"] = "/tmp/other.sdr/metadata.html.lua",
        },
        expect_sidecar = "/tmp/wanted.sdr/metadata.html.lua",
    })
    equal(OfflineLibrary.progress("/tmp/wanted.html", docsettings), 43, "progress of that file")
    -- A document with no sidecar must not borrow another one's progress.
    equal(OfflineLibrary.progress("/tmp/never-opened.html", docsettings), nil, "unknown document")
end)

test("offline copies use a deterministic name", function()
    -- Callers pass components already sanitized by ArticleManager, so the name
    -- matches what downloadHTML has always produced and legacy copies are
    -- still recognized.
    equal(OfflineLibrary.canonicalName("123", "Aristotle Quotes"),
        "123_Aristotle Quotes.html", "canonical name")
    -- No collision counter: the path must stay stable so KOReader keeps the
    -- reading position across downloads.
    equal(OfflineLibrary.canonicalName("123", "Aristotle Quotes"),
        OfflineLibrary.canonicalName("123", "Aristotle Quotes"), "stable across calls")
    equal(OfflineLibrary.canonicalName(123, "Title"), "123_Title.html", "numeric id accepted")
    equal(OfflineLibrary.canonicalName("123", nil), nil, "title required")
    equal(OfflineLibrary.canonicalName(nil, "Title"), nil, "id required")
end)

test("offline lookup prefers the canonical path", function()
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["123_Title.html"] = 10, ["123_Title_1.html"] = 20 })
    equal(OfflineLibrary.find(dir, 123, "Title", lfs), dir .. "/123_Title.html",
        "canonical wins over a newer legacy copy")
end)

test("offline lookup falls back to legacy numbered copies", function()
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["123_Old Title_1.html"] = 10 })
    equal(OfflineLibrary.find(dir, 123, "New Title", lfs), dir .. "/123_Old Title_1.html",
        "legacy copy found after a title change")
    equal(OfflineLibrary.find(dir, 999, "Missing", offlineLfs(dir, {})), nil, "no copy")
end)

test("offline lookup prefers the original copy over an annotated export", function()
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, {
        ["123_Old_1.html"] = 10,
        ["123_Old_notes.html"] = 99,      -- newer, but Gota-authored
        ["123_Old_notes_1.html"] = 98,
    })
    local path, annotated = OfflineLibrary.find(dir, 123, "Absent", lfs)
    equal(path, dir .. "/123_Old_1.html", "original copy wins over annotated exports")
    equal(annotated, false, "reported as a publisher document")
end)

test("a canonical hit is never mistaken for an annotated export", function()
    -- The article's own title ends in "_notes"; its web copy is still a
    -- publisher page and must receive publisher style normalization.
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["123_Release_notes.html"] = 10 })
    local path, annotated = OfflineLibrary.find(dir, 123, "Release_notes", lfs)
    equal(path, dir .. "/123_Release_notes.html", "canonical hit")
    equal(annotated, false, "the canonical name is what downloadHTML writes")
end)

test("find classifies a marked canonical file as annotated", function()
    -- Bookmark 7 was exported as "7_Read_notes.html", then renamed to
    -- "Read_notes": its canonical original name is now that export.
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["7_Read_notes.html"] = 10 })
    local marked = function() return '<meta name="generator" content="Gota annotated export">' end
    local path, annotated = OfflineLibrary.find(dir, 7, "Read_notes", lfs, { read_header = marked })
    equal(path, dir .. "/7_Read_notes.html", "canonical hit")
    equal(annotated, true, "Gota's marker identifies the export")
    local plain = function() return "<html><head><title>Release notes</title>" end
    local _, original = OfflineLibrary.find(dir, 7, "Read_notes", lfs, { read_header = plain })
    equal(original, false, "an unmarked page stays a publisher copy")
end)

test("a canonical hit differing only in case is still checked for the export marker", function()
    -- FAT/exFAT e-reader storage is case-insensitive: renaming bookmark 7 to
    -- "Read_Notes" makes "7_Read_Notes.html" resolve to "7_Read_notes.html".
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["7_Read_Notes.html"] = 10 })
    local marked = function() return '<meta name="generator" content="Gota annotated export">' end
    local _, annotated = OfflineLibrary.find(dir, 7, "Read_Notes", lfs, { read_header = marked })
    equal(annotated, true, "marker found regardless of name case")
end)

test("an annotated export is still readable when it is the only copy", function()
    -- A title that sanitizes to something ending in "_notes" (for example
    -- "Release notes") must not make its own copy invisible.
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["123_Release_notes.html"] = 10 })
    local path, annotated = OfflineLibrary.find(dir, 123, "Absent", lfs)
    equal(path, dir .. "/123_Release_notes.html", "sole candidate is offered")
    equal(annotated, true, "flagged so publisher styling is not forced on it")
end)

test("offline lookup breaks modification-time ties deterministically", function()
    -- Real lfs reports whole seconds, so sibling copies routinely tie and the
    -- winner must not depend on readdir order.
    local dir = "/tmp/exports"
    local entries = { ["123_T_1.html"] = 50, ["123_T_2.html"] = 50, ["123_T_3.html"] = 50 }
    local first = OfflineLibrary.find(dir, 123, "Absent", offlineLfs(dir, entries))
    local reversed = offlineLfs(dir, entries)
    local original_dir = reversed.dir
    reversed.dir = function(target)
        local names = {}
        for name in original_dir(target) do table.insert(names, 1, name) end
        local index = 0
        return function() index = index + 1; return names[index] end
    end
    equal(OfflineLibrary.find(dir, 123, "Absent", reversed), first,
        "same answer regardless of enumeration order")
    equal(first, dir .. "/123_T_3.html", "highest name wins the tie")
end)

test("offline lookup does not confuse id prefixes", function()
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, { ["123_Other.html"] = 10, ["12_Wanted.html"] = 5 })
    equal(OfflineLibrary.find(dir, 12, "Wanted", lfs), dir .. "/12_Wanted.html", "exact id")
    equal(OfflineLibrary.find(dir, 1, "None", lfs), nil, "shorter id does not match")
end)

test("offline lookup picks the most recently modified candidate", function()
    local dir = "/tmp/exports"
    local lfs = offlineLfs(dir, {
        ["123_A_1.html"] = 10,
        ["123_B_2.html"] = 99,
        ["123_C_3.html"] = 50,
    })
    equal(OfflineLibrary.find(dir, 123, "Absent", lfs), dir .. "/123_B_2.html", "newest copy")
end)

test("offline progress reports a whole percentage", function()
    -- KOReader stores percent_finished as a 0..1 fraction.
    equal(OfflineLibrary.progress("/tmp/a.html", offlineDocSettings(0.4321)), 43, "fraction to percent")
    equal(OfflineLibrary.progress("/tmp/a.html", offlineDocSettings(1)), 100, "finished")
    equal(OfflineLibrary.progress("/tmp/a.html", offlineDocSettings(0)), 0, "just started")
    -- Never overstate progress by rounding up.
    equal(OfflineLibrary.progress("/tmp/a.html", offlineDocSettings(0.999)), 99, "floored")
end)

test("offline progress degrades when document settings fail", function()
    local path = "/tmp/a.html"
    equal(OfflineLibrary.progress(path, nil), nil, "missing module")
    equal(OfflineLibrary.progress(path, {}), nil, "module without the read-only API")
    equal(OfflineLibrary.progress(path, offlineDocSettings(nil)), nil, "no stored progress")
    equal(OfflineLibrary.progress(path, offlineDocSettings(0.5, { sidecars = {} })), nil, "no sidecar")
    equal(OfflineLibrary.progress(path, offlineDocSettings(0.5, { throws_find = true })), nil, "throwing lookup")
    equal(OfflineLibrary.progress(path, offlineDocSettings(0.5, { throws_open = true })), nil, "throwing open")
    equal(OfflineLibrary.progress(path, offlineDocSettings(0.5, { throws_read = true })), nil, "throwing read")
    equal(OfflineLibrary.progress(path, offlineDocSettings(1.5)), nil, "out of range")
    equal(OfflineLibrary.progress(path, offlineDocSettings(-0.1)), nil, "negative")
end)

local API = require("gota_api")

test("Raindrop search expression quotes tags and embeds type", function()
    equal(
        API.buildSearchExpression("swift", { tag = "coffee beans", type = "Article" }),
        'swift #"coffee beans" type:article'
    )
    equal(API.buildSearchExpression("", { tag = 'a"b\\c' }), [=[#"a\"b\\c"]=])
end)

test("every documented content type is accepted as a filter", function()
    -- Raindrop documents: link, article, image, video, document, audio.
    -- An unrecognized type is dropped silently, so the user would get
    -- unfiltered results with no indication the filter was ignored.
    for _, content_type in ipairs({ "link", "article", "image", "video", "document", "audio" }) do
        equal(API.buildSearchExpression("", { type = content_type }),
            "type:" .. content_type, content_type .. " filter")
        equal(API.buildSearchExpression("", { exclude_type = content_type }),
            "-type:" .. content_type, content_type .. " exclusion")
    end
end)

test("structured search operators are allowlisted and deterministic", function()
    equal(API.buildSearchExpression("", {
        match_or = true,
        important = true,
        exclude_tag = "later",
        exclude_type = "video",
        notag = true,
        file = true,
        reminder = true,
        cache_ready = true,
        created = ">2026-08",
        last_update = "<2026-08-15",
    }), "match:OR -#later -type:video ❤️ notag:true file:true reminder:true " ..
        "cache.status:ready created:>2026-08 lastUpdate:<2026-08-15")
end)

test("Raindrop pagination enforces documented zero-based limits", function()
    local page, perpage = API.normalizePagination(0, 50)
    equal(page, 0, "page")
    equal(perpage, 50, "perpage")
    equal(API.normalizePagination(-1, 25), nil, "negative page")
    equal(API.normalizePagination(0, 51), nil, "oversized page")
    equal(API.normalizePagination(1.5, 25), nil, "fractional page")
end)

test("API rejects insecure or credential-bearing server URLs", function()
    local settings = { getToken = function() return "token" end }
    local ok_http = pcall(function() API:new(settings, "http://api.raindrop.io/rest/v1") end)
    local ok_creds = pcall(function() API:new(settings, "https://user@example.com/rest/v1") end)
    equal(ok_http, false, "HTTP URL")
    equal(ok_creds, false, "credential-bearing URL")
    truthy(API:new(settings, "https://api.raindrop.io/rest/v1"), "HTTPS API")
end)

test("cache redirect strips Authorization and requires HTTPS", function()
    local api = API:new({ getToken = function() return "secret" end })
    local calls = {}
    function api:_performRequest(url, method, body, include_authorization)
        calls[#calls + 1] = { url = url, auth = include_authorization }
        if #calls == 1 then
            return "", nil, 307, { Location = "https://storage.example/cache.html" }
        end
        return "<html>cached</html>", nil, 200, {}
    end

    local result, err = api:makeRequest("/raindrop/7/cache")
    equal(err, nil, "redirect error")
    equal(result, "<html>cached</html>", "cache body")
    equal(calls[1].auth, true, "API authorization")
    equal(calls[2].auth, false, "redirect authorization")
    equal(calls[2].url, "https://storage.example/cache.html", "redirect URL")
end)

test("cache redirect refuses downgrade to HTTP", function()
    local api = API:new({ getToken = function() return "secret" end })
    function api:_performRequest()
        return "", nil, 307, { Location = "http://storage.example/cache.html" }
    end
    local result, err = api:makeRequest("/raindrop/7/cache")
    equal(result, nil, "result")
    truthy(err and err:find("unsafe", 1, true), "unsafe redirect error")
end)

test("invalid JSON is contained and returned as an error", function()
    local api = API:new({ getToken = function() return "secret" end })
    function api:_performRequest() return "invalid-json", nil, 200, {} end
    local result, err = api:makeRequest("/user")
    equal(result, nil, "result")
    truthy(err and err:find("Invalid JSON", 1, true), "JSON error")
end)

test("successful HTTP responses with result=false are rejected", function()
    local api = API:new({ getToken = function() return "secret" end })
    function api:_performRequest()
        return '{"result":false,"errorMessage":"rejected"}', nil, 200, {}
    end
    local result, err = api:makeRequest("/user")
    equal(result, nil, "result")
    contains(err, "rejected", "API error detail")
end)

test("cache downloads reject empty 204 and non-redirect 304 responses", function()
    local api = API:new({ getToken = function() return "secret" end })
    function api:_performRequest()
        return "", nil, 204, {}
    end
    local result_204, err_204 = api:makeRequest("/raindrop/7/cache")
    equal(result_204, nil, "204 result")
    contains(err_204, "Empty server response", "204 error")

    function api:_performRequest()
        return "", nil, 304, { Location = "https://storage.example/cache.html" }
    end
    local result_304, err_304 = api:makeRequest("/raindrop/7/cache")
    equal(result_304, nil, "304 result")
    contains(err_304, "Unexpected redirect", "304 error")
end)

test("transient server errors retry with bounded delay", function()
    local api = API:new({ getToken = function() return "secret" end })
    local attempts = 0
    local delays = {}
    function api:makeRequest()
        attempts = attempts + 1
        if attempts == 1 then return nil, "temporary", 503, {} end
        return { ok = true }, nil, 200, {}
    end
    api.sleep = function(delay) delays[#delays + 1] = delay end

    local result, err = api:makeRequestWithRetry("/user")
    equal(err, nil, "retry error")
    equal(result.ok, true, "retry result")
    equal(attempts, 2, "attempt count")
    equal(delays[1], 0.5, "first retry delay")
end)

test("rate limiting honors Retry-After before retrying", function()
    local api = API:new({ getToken = function() return "secret" end })
    local attempts = 0
    local delay
    function api:makeRequest()
        attempts = attempts + 1
        if attempts == 1 then
            return nil, "rate limited", 429, { ["Retry-After"] = "2" }
        end
        return { ok = true }, nil, 200, {}
    end
    api.sleep = function(value) delay = value end
    local result, err = api:makeRequestWithRetry("/user")
    equal(err, nil, "retry error")
    equal(result.ok, true, "retry result")
    equal(delay, 2, "Retry-After delay")
end)

test("long rate-limit windows do not freeze the UI thread", function()
    local api = API:new({ getToken = function() return "secret" end })
    local attempts = 0
    local slept = false
    function api:makeRequest()
        attempts = attempts + 1
        return nil, "rate limited", 429, { ["Retry-After"] = "20" }
    end
    api.sleep = function() slept = true end
    local result, err = api:makeRequestWithRetry("/user")
    equal(result, nil, "result")
    equal(attempts, 1, "attempt count")
    equal(slept, false, "sleep")
    contains(err, "retry later", "retry guidance")
    API.clearRateLimit()
end)

test("HTTPS requests bypass and restore KOReader's unsupported HTTP proxy", function()
    local https = require("ssl.https")
    local original_request = https.request
    local configured_proxy = "http://proxy.example:3128"
    local request_saw_proxy
    http.PROXY = configured_proxy
    https.request = function(request)
        request_saw_proxy = http.PROXY
        request.sink('{"ok":true}')
        request.sink(nil)
        return 1, 200, {}, "HTTP/1.1 200 OK"
    end

    local api = API:new({ getToken = function() return "secret" end })
    local result, err = api:makeRequestWithRetry("/user")

    https.request = original_request
    equal(err, nil, "request error")
    equal(result.ok, true, "request result")
    equal(request_saw_proxy, nil, "proxy during HTTPS request")
    equal(http.PROXY, configured_proxy, "restored proxy")
    http.PROXY = nil
end)

test("HTTPS request exceptions still restore KOReader's HTTP proxy", function()
    local https = require("ssl.https")
    local original_request = https.request
    local configured_proxy = "http://proxy.example:3128"
    http.PROXY = configured_proxy
    https.request = function()
        error("simulated TLS failure")
    end

    local api = API:new({ getToken = function() return "secret" end })
    local result, err = api:makeRequestWithRetry("/user", "GET", nil, 1)

    https.request = original_request
    equal(result, nil, "request result")
    contains(err, "simulated TLS failure", "request error")
    equal(http.PROXY, configured_proxy, "restored proxy")
    http.PROXY = nil
end)

test("bounded sink aborts only after crossing the configured limit", function()
    local chunks = {}
    local sink, state = API.boundedSink(function(chunk)
        if chunk then chunks[#chunks + 1] = chunk end
        return 1
    end, 5)
    equal(sink("12"), 1, "first chunk")
    equal(sink("345"), 1, "exact limit")
    local ok, err = sink("6")
    equal(ok, nil, "oversized result")
    equal(err, API.RESPONSE_TOO_LARGE, "oversized error")
    equal(state.received, 6, "received bytes")
    equal(table.concat(chunks), "12345", "forwarded content")
end)

test("permanent copy file mode streams atomically and cleans oversized parts", function()
    local https = require("ssl.https")
    local original_request = https.request
    local target = "/tmp/gota_test_cache_download.html"
    os.remove(target)
    os.remove(target .. ".part")
    https.request = function(request)
        request.sink("12")
        request.sink("345")
        request.sink(nil)
        return 1, 200, { ["Content-Encoding"] = "identity" }, "HTTP/1.1 200 OK"
    end
    local api = API:new({ getToken = function() return "secret" end })
    local result, err = api:downloadRaindropCache(7, target, 5)
    equal(err, nil, "download error")
    equal(result, target, "download path")
    local file = assert(io.open(target, "rb"))
    equal(file:read("*a"), "12345", "download contents")
    file:close()
    os.remove(target)

    https.request = function(request)
        local ok, sink_error = request.sink("123456")
        return ok, sink_error, {}, ""
    end
    local oversized, oversized_error = api:downloadRaindropCache(7, target, 5)
    https.request = original_request
    equal(oversized, nil, "oversized result")
    contains(oversized_error, "size limit", "oversized error")
    equal(io.open(target .. ".part", "rb"), nil, "temporary cleanup")
end)

test("gzip cache responses are decoded for text and atomic file modes", function()
    local https = require("ssl.https")
    local original_request = https.request
    local expected = "<html><body>compressed copy</body></html>"
    local compressed = hexBytes(
        "1f8b0800000000000003b3c928c9cdb1b349ca4fa9b44bcecf2d284a2d2e4e4d" ..
        "5148ce2fa8b4d1078bdae883950000c741952029000000"
    )
    https.request = function(request)
        request.sink(compressed)
        request.sink(nil)
        return 1, 200, { ["Content-Encoding"] = "gzip" }, "HTTP/1.1 200 OK"
    end

    local api = API:new({ getToken = function() return "secret" end })
    local text_result, text_error = api:getRaindropCache(7, 1024)
    equal(text_error, nil, "text error")
    equal(text_result, expected, "decoded text")

    local target = "/tmp/gota_test_gzip_download.html"
    os.remove(target)
    os.remove(target .. ".part")
    os.remove(target .. ".part.decoded")
    local file_result, file_error = api:downloadRaindropCache(7, target, 1024)
    https.request = original_request
    equal(file_error, nil, "file error")
    equal(file_result, target, "file result")
    local file = assert(io.open(target, "rb"))
    equal(file:read("*a"), expected, "decoded file")
    file:close()
    os.remove(target)
    equal(io.open(target .. ".part", "rb"), nil, "compressed part cleanup")
    equal(io.open(target .. ".part.decoded", "rb"), nil, "decoded part cleanup")
end)

test("gzip expansion respects the decompressed limit and cleans partial files", function()
    local https = require("ssl.https")
    local original_request = https.request
    local compressed = hexBytes("1f8b08000000000000034b4ca43d0000647a70af64000000")
    https.request = function(request)
        request.sink(compressed)
        request.sink(nil)
        return 1, 200, { ["content-encoding"] = "gzip" }, "HTTP/1.1 200 OK"
    end

    local target = "/tmp/gota_test_gzip_limit.html"
    os.remove(target)
    os.remove(target .. ".part")
    os.remove(target .. ".part.decoded")
    local api = API:new({ getToken = function() return "secret" end })
    local result, err = api:downloadRaindropCache(7, target, 30)
    https.request = original_request
    equal(result, nil, "oversized decoded result")
    contains(err, "Decompressed response exceeds", "decoded limit error")
    equal(io.open(target, "rb"), nil, "target cleanup")
    equal(io.open(target .. ".part", "rb"), nil, "compressed cleanup")
    equal(io.open(target .. ".part.decoded", "rb"), nil, "decoded cleanup")
end)

test("unsupported cache encodings report the received value", function()
    local https = require("ssl.https")
    local original_request = https.request
    https.request = function(request)
        request.sink("encoded payload")
        request.sink(nil)
        return 1, 200, { ["Content-Encoding"] = "br" }, "HTTP/1.1 200 OK"
    end
    local api = API:new({ getToken = function() return "secret" end })
    local result, err = api:getRaindropCache(7, 1024)
    https.request = original_request
    equal(result, nil, "unsupported result")
    contains(err, "Unsupported server content encoding: br", "unsupported error")
end)

test("gzip signatures are decoded when a CDN omits the encoding header", function()
    local https = require("ssl.https")
    local original_request = https.request
    local expected = "<html><body>compressed copy</body></html>"
    local compressed = hexBytes(
        "1f8b0800000000000003b3c928c9cdb1b349ca4fa9b44bcecf2d284a2d2e4e4d" ..
        "5148ce2fa8b4d1078bdae883950000c741952029000000"
    )
    https.request = function(request)
        request.sink(compressed)
        request.sink(nil)
        return 1, 200, {}, "HTTP/1.1 200 OK"
    end
    local api = API:new({ getToken = function() return "secret" end })
    local result, err = api:getRaindropCache(7, 1024)
    https.request = original_request
    equal(err, nil, "signature decode error")
    equal(result, expected, "signature decoded response")
end)

test("mutating requests never retry automatically", function()
    local api = API:new({ getToken = function() return "secret" end })
    local attempts = 0
    function api:makeRequest()
        attempts = attempts + 1
        return nil, "temporary", 503, {}
    end
    local result = api:makeRequestWithRetry("/raindrop/7", "PUT", "{}", 3)
    equal(result, nil, "result")
    equal(attempts, 1, "attempt count")
end)

test("forced raindrop reload bypasses the response cache", function()
    local api = API:new({ getToken = function() return "secret" end })
    local observed = {}
    function api:cachedRequest(endpoint, method, body, use_cache)
        observed[#observed + 1] = use_cache == nil and "default" or use_cache
        return { item = { _id = 7 } }
    end
    api:getRaindrop(7)
    api:getRaindrop(7, true)
    equal(#observed, 2, "call count")
    equal(observed[1], "default", "normal cache mode")
    equal(observed[2], false, "forced cache mode")
end)

test("all-tags request uses the documented endpoint without collection ID", function()
    local api = API:new({ getToken = function() return "secret" end })
    local endpoint
    function api:cachedRequest(value)
        endpoint = value
        return { items = {} }
    end
    api:getTags()
    equal(endpoint, "/tags", "all-tags endpoint")
    api:getTags(42)
    equal(endpoint, "/tags/42", "collection-tags endpoint")
end)

test("root and child collection envelopes merge without duplicate IDs", function()
    local api = API:new({ getToken = function() return "secret" end })
    function api:getRootCollections()
        return { count = 2, items = { { _id = 1 }, { _id = 2 } } }
    end
    function api:getChildCollections()
        return { items = { { _id = 2 }, { _id = 3, parent = { ["$id"] = 1 } } } }
    end
    local collections, err = api:getCollections()
    equal(err, nil, "collections error")
    equal(#collections.items, 3, "collection count")
    equal(collections.count, 3, "envelope count")
    equal(collections.items[3]._id, 3, "child ID")
end)

test("collection structure degrades optional sources without mutating roots", function()
    local root_items = { { _id = 1 } }
    local api = API:new({ getToken = function() return "secret" end })
    function api:getRootCollections() return { items = root_items } end
    function api:getUser() return nil, "user unavailable" end
    function api:getChildCollections() return nil, "children unavailable" end
    local structure, err = api:getCollectionStructure()
    equal(err, nil, "error")
    equal(structure.roots, root_items, "root array")
    equal(#structure.groups, 0, "groups")
    equal(#structure.children, 0, "children")
    equal(#structure.warnings, 2, "warnings")
end)

test("search scopes collection and ranks only textual queries", function()
    local api = API:new({ getToken = function() return "secret" end })
    local endpoints = {}
    function api:cachedRequest(endpoint)
        endpoints[#endpoints + 1] = endpoint
        return { items = {} }
    end
    api:searchRaindrops("kindle", 0, 25, nil, nil,
        { collection_id = 42, nested = true })
    contains(endpoints[1], "/raindrops/42?", "collection endpoint")
    contains(endpoints[1], "nested=true", "nested")
    contains(endpoints[1], "sort=score", "relevance")
    api:searchRaindrops("", 0, 25, { notag = true })
    contains(endpoints[2], "search=notag%3Atrue", "filter expression")
    contains(endpoints[2], "sort=-created", "filter sort")
    equal(endpoints[2]:find("sort=score", 1, true), nil, "no relevance sort")
end)

test("filters use one popularity-sorted endpoint", function()
    local api = API:new({ getToken = function() return "secret" end })
    local endpoint
    function api:cachedRequest(value) endpoint = value return { tags = {}, types = {} } end
    local response = api:getFilters(12)
    truthy(response, "response")
    equal(endpoint, "/filters/12?tagsSort=-count", "filters endpoint")
end)

test("highlights use open pagination endpoints without count", function()
    local api = API:new({ getToken = function() return "secret" end })
    local endpoint
    function api:cachedRequest(value) endpoint = value return { items = {} } end
    truthy(api:getHighlights(nil, 0, 25), "global highlights")
    equal(endpoint, "/highlights?perpage=25&page=0", "global endpoint")
    truthy(api:getHighlights(42, 1, 25), "collection highlights")
    equal(endpoint, "/highlights/42?perpage=25&page=1", "collection endpoint")
end)

test("bookmark updates are allowlisted and Trash refuses permanent deletion", function()
    local api = API:new({ getToken = function() return "secret" end })
    local calls = {}
    function api:makeRequestWithRetry(endpoint, method, body)
        calls[#calls + 1] = { endpoint = endpoint, method = method, body = body }
        if method == "DELETE" then return { result = true } end
        return { result = true, item = { _id = 7, important = true } }
    end
    local updated = api:updateRaindrop(7, { important = true })
    truthy(updated and updated.item, "updated item")
    equal(calls[1].method, "PUT", "update method")
    contains(calls[1].body, '"important":true', "update body")
    truthy(api:updateRaindrop(7, { tags = {} }), "clear tags")
    contains(calls[2].body, '"tags":[]', "empty tags array")
    local rejected = api:updateRaindrop(7, { title = "not allowed" })
    equal(rejected, nil, "unknown field")
    equal(api:updateRaindrop(7, { tags = { unexpected = "tag" } }), nil, "non-list tags")
    equal(#calls, 2, "no rejected request")
    equal(api:trashRaindrop(7, -99), nil, "Trash safety")
    equal(#calls, 2, "no permanent DELETE")
    truthy(api:trashRaindrop(7, 42), "move to Trash")
    equal(calls[3].method, "PUT", "Trash method")
    contains(calls[3].body, '"collection":{"$id":-99}', "explicit Trash destination")
end)

test("raindrop list accepts an undocumented missing count", function()
    local api = API:new({ getToken = function() return "secret" end })
    function api:cachedRequest()
        return { result = true, items = {} }
    end
    local result, err = api:getRaindrops(0, 0, 25, "-created")
    equal(err, nil, "error")
    truthy(result and result.items, "result")
    equal(result.count, nil, "optional count")
end)

local ArticleManager = require("gota_article_manager")

test("article cache state requires downloaded HTML", function()
    local manager = ArticleManager:new({}, {}, {}, {
        showProgress = noop,
        hideProgress = noop,
        notify = noop,
    })
    equal(manager:hasValidCache({ cache = { status = "ready", size = 42 } }), false)
    equal(manager:hasValidCache({ cache = { status = "ready", text = "  " } }), false)
    equal(manager:hasValidCache({ cache = { status = "ready", text = "<p>x</p>" } }), true)
end)

test("cache metadata preflight prevents oversized memory requests", function()
    local calls = 0
    local notifications = 0
    local manager = ArticleManager:new({
        getRaindropCache = function() calls = calls + 1 return "unexpected" end,
    }, {}, {}, {
        showProgress = noop,
        hideProgress = noop,
        notify = function() notifications = notifications + 1 end,
    })
    manager:setSettings({ getMaxCacheMemoryBytes = function() return 1024 end })
    local item, err = manager:loadCacheContent(
        { _id = 7, cache = { status = "ready", size = 1025 } })
    equal(calls, 0, "network calls")
    equal(item.cache.text, nil, "HTML")
    contains(err, "configured limit", "specific size error")
    equal(notifications, 0, "manager notifications")
end)

test("explicit cache retries bypass a remembered download error", function()
    local calls = 0
    local manager = ArticleManager:new({
        getRaindropCache = function()
            calls = calls + 1
            if calls == 1 then return nil, "temporary cache failure" end
            return "<html>recovered</html>"
        end,
    }, {}, {}, { showProgress = noop, hideProgress = noop, notify = noop })
    manager:setSettings({ getMaxCacheMemoryBytes = function() return 1024 end })

    local item, first_error = manager:loadCacheContent(
        { _id = 7, cache = { status = "ready", size = 42 } })
    equal(first_error, "temporary cache failure", "first error")
    equal(calls, 1, "first attempt")

    local unchanged, remembered_error = manager:loadCacheContent(item)
    equal(unchanged, item, "remembered item")
    equal(remembered_error, "temporary cache failure", "remembered error")
    equal(calls, 1, "automatic retry suppressed")

    local recovered, retry_error = manager:loadCacheContent(item, { retry = true })
    equal(retry_error, nil, "retry error")
    equal(recovered.cache.text, "<html>recovered</html>", "retry content")
    equal(calls, 2, "explicit retry")
end)

test("reader precondition failure keeps the current menu open", function()
    local closed = false
    local notifications = 0
    local manager = ArticleManager:new({
        downloadRaindropCache = function() return nil, "download failed" end,
    }, {}, {}, {
        showProgress = noop,
        hideProgress = noop,
        notify = function() notifications = notifications + 1 end,
    })
    local opened = manager:openInReader(
        { _id = 7, cache = { status = "ready", size = 42 } },
        function() closed = true end,
        noop
    )
    equal(opened, false, "reader result")
    equal(closed, false, "menu close")
    equal(notifications, 1, "notification count")
end)

test("ArticleManager requests style normalization for full reader", function()
    local shown, requested_bytes, requested_path
    local manager = ArticleManager:new({
        downloadRaindropCache = function(_, _, path, max_bytes)
            requested_path = path
            requested_bytes = max_bytes
            return path
        end,
    }, {}, {
        show = function(_, options) shown = options; return true end,
    }, {
        showProgress = noop,
        hideProgress = noop,
        notify = noop,
    })
    manager:setSettings({
        getMaxCacheFileBytes = function() return 512 * 1024 * 1024 end,
    })
    local raindrop = { _id = 7, cache = { status = "ready", size = 42, text = "<html>" } }
    equal(manager:openInReader(raindrop, nil, noop), true, "reader result")
    equal(shown.normalize_styles, true, "normalization requested")
    equal(shown.path, requested_path, "reader opens the downloaded file")
    equal(shown.path, manager:getReaderCachePath(7), "managed reader path")
    -- The presentation policy must not disturb the streaming download budget.
    equal(requested_bytes, 512 * 1024 * 1024, "configured file limit unchanged")
    equal(raindrop.cache.text, nil, "in-memory copy released")
end)

-- ArticleManager resolves lfs through require at call time, so tests swap the
-- loaded module to describe what the export folder contains.
local function withExportFolder(entries, body)
    local original = package.loaded["libs/libkoreader-lfs"]
    package.loaded["libs/libkoreader-lfs"] = {
        attributes = function(path, field)
            if field == "mode" and path:sub(-1) == "/" then return "directory" end
            local name = path:match("([^/]+)$")
            if not name or entries[name] == nil then return nil end
            if field == "mode" then return "file" end
            if field == "modification" then return entries[name] end
            return nil
        end,
        dir = function()
            local names = { ".", ".." }
            for name in pairs(entries) do names[#names + 1] = name end
            table.sort(names)
            local index = 0
            return function() index = index + 1; return names[index] end
        end,
    }
    local ok, err = pcall(body)
    package.loaded["libs/libkoreader-lfs"] = original
    if not ok then error(err, 0) end
end

local function offlineManager(entries, api)
    local manager = ArticleManager:new(api or {}, {}, {}, {
        showProgress = noop, hideProgress = noop, notify = noop,
    })
    manager:setSettings({
        getFullDownloadPath = function() return "/tmp/exports/" end,
        getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
    })
    return manager
end

test("offline download writes a deterministic path", function()
    local written
    withExportFolder({}, function()
        local manager = offlineManager({}, {
            downloadRaindropCache = function(_, _, path) written = path; return path end,
        })
        local saved = manager:downloadHTML({ _id = 123, title = "Aristotle Quotes",
            cache = { status = "ready" } })
        -- The name comes from the existing sanitizer, so it matches what
        -- downloadHTML has always written and legacy copies stay recognizable.
        -- KOReader's getSafeFilename keeps spaces, so the device does too.
        equal(saved, "/tmp/exports/123_Aristotle Quotes.html", "returned path")
    end)
    -- No collision counter: the path must stay stable for KOReader's sidecar.
    equal(written, "/tmp/exports/123_Aristotle Quotes.html", "written path")
end)

test("offline download reuses an existing copy instead of duplicating", function()
    local written
    -- A copy saved before this feature, under the older title.
    withExportFolder({ ["123_Old_Title_1.html"] = 50 }, function()
        local manager = offlineManager({}, {
            downloadRaindropCache = function(_, _, path) written = path; return path end,
        })
        manager:downloadHTML({ _id = 123, title = "New Title", cache = { status = "ready" } })
    end)
    equal(written, "/tmp/exports/123_Old_Title_1.html",
        "reuses the located copy so the reading position survives")
end)

local function realExportFolder(files)
    local dir = os.tmpname()
    os.remove(dir)
    os.execute("mkdir -p '" .. dir .. "'")
    for name, contents in pairs(files) do
        local file = assert(io.open(dir .. "/" .. name, "wb"))
        file:write(contents)
        file:close()
    end
    local function read(name)
        local file = io.open(dir .. "/" .. name, "rb")
        if not file then return nil end
        local contents = file:read("*a")
        file:close()
        return contents
    end
    local function remove()
        for name in pairs(files) do os.remove(dir .. "/" .. name) end
        os.remove(dir)
    end
    return dir, read, remove
end

local function renamedTitleDownload(existing_contents)
    local dir, read, remove = realExportFolder({ ["7_Read_notes.html"] = existing_contents })
    local notices, saved = {}
    local ok, failure = pcall(withExportFolder, { ["7_Read_notes.html"] = 10 }, function()
        local manager = ArticleManager:new({
            downloadRaindropCache = function(_, _, path)
                local file = assert(io.open(path, "wb"))
                file:write("<html>NEW RAW ARTICLE</html>")
                file:close()
                return path
            end,
        }, {}, {}, {
            showProgress = noop, hideProgress = noop,
            notify = function(text) notices[#notices + 1] = text end,
        })
        manager:setSettings({
            getFullDownloadPath = function() return dir .. "/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        saved = manager:downloadHTML({ _id = 7, title = "Read_notes", cache = { status = "ready" } })
    end)
    local contents = read("7_Read_notes.html")
    remove()
    if not ok then error(failure, 0) end
    return saved, contents, notices
end

test("a title renamed to <old>_notes never replaces the annotated export", function()
    local export = '<html><head><meta name="generator" content="Gota annotated export"></head>'
        .. "<body>my notes</body></html>"
    local saved, contents, notices = renamedTitleDownload(export)
    equal(saved, nil, "download refused")
    equal(contents, export, "annotated export intact")
    contains(notices[1] or "", "notes", "user told why")
end)

test("a genuine original whose title ends in _notes is still updated", function()
    local saved, contents = renamedTitleDownload("<html><body>old publisher copy</body></html>")
    truthy(saved, "download allowed")
    equal(contents, "<html>NEW RAW ARTICLE</html>", "original copy refreshed")
end)

test("offline paths require a documented integer id", function()
    withExportFolder({}, function()
        local manager = offlineManager({})
        -- Raindrop documents _id as Integer. Anything else would collapse
        -- through sanitizeID into a shared name and let one article overwrite
        -- another's copy and inherit its reading position.
        equal(manager:getOfflinePath({ _id = "12345.5", title = "A" }, true), nil, "float-like id")
        equal(manager:getOfflinePath({ _id = false, title = "A" }, true), nil, "boolean id")
        equal(manager:getOfflinePath({ _id = {}, title = "A" }, true), nil, "table id")
        equal(manager:getOfflinePath({ _id = "abc", title = "A" }, true), nil, "non-numeric id")
        -- math.floor(inf) == inf and %d saturates, so both would collapse to
        -- the same maximum-integer name.
        equal(manager:getOfflinePath({ _id = 1/0, title = "A" }, true), nil, "infinite id")
        equal(manager:getOfflinePath({ _id = 1e300, title = "A" }, true), nil, "unrepresentable id")
        equal(manager:getOfflinePath({ _id = 123, title = "A" }, true),
            "/tmp/exports/123_A.html", "integer id")
        equal(manager:getOfflinePath({ _id = "123", title = "A" }, true),
            "/tmp/exports/123_A.html", "numeric string id")
    end)
end)

test("re-downloading refuses to overwrite the document being read", function()
    withExportFolder({ ["123_Title.html"] = 10 }, function()
        local downloads, notices = 0, 0
        local manager = ArticleManager:new(
            { downloadRaindropCache = function(_, _, path) downloads = downloads + 1; return path end },
            {},
            { isDocumentOpen = function(_, path) return path == "/tmp/exports/123_Title.html" end },
            { showProgress = noop, hideProgress = noop,
              notify = function() notices = notices + 1 end })
        manager:setSettings({
            getFullDownloadPath = function() return "/tmp/exports/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        -- os.rename over an open document leaves the reader on a stale inode and
        -- then writes a position measured against the old DOM into the sidecar.
        equal(manager:downloadHTML({ _id = 123, title = "Title",
            cache = { status = "ready" } }), nil, "refused")
        equal(downloads, 0, "nothing downloaded")
        equal(notices, 1, "user told why")
    end)
end)

test("a failed refresh targets the existing copy and reports the error", function()
    withExportFolder({ ["123_T.html"] = 10 }, function()
        local target, message
        local manager = ArticleManager:new(
            { downloadRaindropCache = function(_, _, path)
                target = path
                return nil, "network unreachable"
            end },
            {}, {},
            { showProgress = noop, hideProgress = noop,
              notify = function(text) message = text end })
        manager:setSettings({
            getFullDownloadPath = function() return "/tmp/exports/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        equal(manager:downloadHTML({ _id = 123, title = "T",
            cache = { status = "ready" } }), nil, "failure reported to the caller")
        -- The download must aim at the copy already on disk; gota_api writes to
        -- "<target>.part" and only renames after a 2xx, which is what keeps the
        -- previous copy intact when this fails.
        equal(target, "/tmp/exports/123_T.html", "aimed at the existing copy")
        truthy(message and message:find("network unreachable", 1, true), "reason surfaced")
    end)
end)

test("a malformed article reports the real reason it cannot be saved", function()
    withExportFolder({}, function()
        local message
        local manager = ArticleManager:new({}, {}, {}, {
            showProgress = noop, hideProgress = noop,
            notify = function(text) message = text end,
        })
        manager:setSettings({
            getFullDownloadPath = function() return "/tmp/exports/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        -- The export directory is fine; the id is not.
        equal(manager:downloadHTML({ _id = false, title = "T", cache = { status = "ready" } }), nil)
        equal(message ~= nil and message:find("directory", 1, true), nil,
            "does not blame the directory")
    end)
end)

test("filenames work on releases without KOReader's safe-filename helper", function()
    -- Stubbing getSafeFilename made the suite exercise the device branch, but
    -- older KOReader releases still take Gota's own fallback.
    local util = package.loaded["util"] or require("util")
    local original = util.getSafeFilename
    util.getSafeFilename = nil
    local ok, err = pcall(function()
        local manager = ArticleManager:new({}, {}, {}, {
            showProgress = noop, hideProgress = noop, notify = noop,
        })
        equal(manager:sanitizeFilename("Aristotle Quotes", 80), "Aristotle_Quotes",
            "fallback replaces spaces")
        equal(manager:sanitizeFilename("a/b:c", 80), "a_b_c", "fallback replaces separators")
        equal(manager:sanitizeFilename("", 80), "untitled", "empty title")
    end)
    util.getSafeFilename = original
    if not ok then error(err, 0) end
end)

test("a download never targets Gota's own annotated export", function()
    withExportFolder({ ["900_Foo_notes.html"] = 10 }, function()
        local manager = offlineManager({})
        -- The annotated export holds the user's notes and highlights. The
        -- atomic rename that finalizes a download would destroy it.
        equal(manager:getOfflinePath({ _id = 900, title = "Foo" }, true),
            "/tmp/exports/900_Foo.html", "download aims at the web-copy name")
        -- Reading it is still fine when it is the only copy present.
        equal(manager:getOfflinePath({ _id = 900, title = "Foo" }, false),
            "/tmp/exports/900_Foo_notes.html", "still readable")
    end)
end)

test("an annotated copy is opened without publisher normalization", function()
    withExportFolder({ ["900_Foo_notes.html"] = 10 }, function()
        local shown
        local manager = ArticleManager:new({}, {}, {
            show = function(_, options) shown = options; return true end,
        }, { showProgress = noop, hideProgress = noop, notify = noop })
        manager:setSettings({
            getFullDownloadPath = function() return "/tmp/exports/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        equal(manager:openOfflineCopy({ _id = 900, title = "Foo" }, nil, noop), true, "opened")
        equal(shown.normalize_styles, false, "Gota-authored document left alone")
    end)
end)

test("saved files are opened without normalization unless asked", function()
    local shown
    local manager = ArticleManager:new({}, {}, {
        show = function(_, options) shown = options; return true end,
    }, { showProgress = noop, hideProgress = noop, notify = noop })
    manager:openSavedFile("/tmp/x.html")
    equal(shown.normalize_styles, false, "default is to leave a document alone")
    manager:openSavedFile("/tmp/x.html", { normalize_styles = true })
    equal(shown.normalize_styles, true, "opt in explicitly")
end)

test("offline state reports the copy and its progress", function()
    withExportFolder({ ["123_Title.html"] = 10 }, function()
        local manager = offlineManager({})
        manager:setDocSettings(offlineDocSettings(0.43, {
            sidecars = { ["/tmp/exports/123_Title.html"] = "/tmp/exports/123_Title.sdr/m.lua" },
        }))
        local state = manager:getOfflineState({ _id = 123, title = "Title" })
        equal(state.path, "/tmp/exports/123_Title.html", "offline path")
        equal(state.percent, 43, "progress percent")
        -- Cleanup must never consider an export-folder file its own.
        equal(manager:isManagedReaderPath(state.path), false, "not a managed reader file")
    end)
    withExportFolder({}, function()
        equal(offlineManager({}):getOfflineState({ _id = 123, title = "Title" }), nil, "no copy")
    end)
end)

test("opening an offline copy keeps it and normalizes styles", function()
    withExportFolder({ ["123_Title.html"] = 10 }, function()
        local shown
        local manager = ArticleManager:new({}, {}, {
            show = function(_, options) shown = options; return true end,
        }, { showProgress = noop, hideProgress = noop, notify = noop })
        manager:setSettings({
            getFullDownloadPath = function() return "/tmp/exports/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        equal(manager:openOfflineCopy({ _id = 123, title = "Title" }, nil, noop), true, "opened")
        equal(shown.path, "/tmp/exports/123_Title.html", "opens the saved copy")
        equal(shown.normalize_styles, true, "same reading experience as the full reader")
    end)
end)

test("opening a vanished offline copy fails without opening a reader", function()
    withExportFolder({}, function()
        local shown, notices = false, 0
        local manager = ArticleManager:new({}, {}, {
            show = function() shown = true; return true end,
        }, { showProgress = noop, hideProgress = noop,
             notify = function() notices = notices + 1 end })
        manager:setSettings({
            getFullDownloadPath = function() return "/tmp/exports/" end,
            getMaxCacheFileBytes = function() return 128 * 1024 * 1024 end,
        })
        equal(manager:openOfflineCopy({ _id = 123, title = "Title" }, nil, noop), false, "not opened")
        equal(shown, false, "reader never invoked")
        equal(notices, 1, "user informed")
    end)
end)

test("reader cache files are isolated from permanent exports", function()
    local manager = ArticleManager:new({}, {}, {}, {
        showProgress = noop,
        hideProgress = noop,
        notify = noop,
    })
    equal(manager:getReaderCachePath(42), "/tmp/cache/gota/raindrop_42.html")
end)

test("reader cleanup is confined, idempotent, and preserves sidecars", function()
    local manager = ArticleManager:new({}, {}, {}, {
        showProgress = noop, hideProgress = noop, notify = noop,
    })
    local cache_dir = "/tmp/cache/gota"
    local active = cache_dir .. "/raindrop_2.html"
    local files = {
        [cache_dir .. "/raindrop_1.html"] = true,
        [cache_dir .. "/raindrop_1.html.part"] = true,
        [active] = true,
        [cache_dir .. "/raindrop_3.html.part"] = true,
        [cache_dir .. "/raindrop_1.sdr"] = true,
        [cache_dir .. "/other.html"] = true,
    }
    local names = { ".", "..", "raindrop_1.html", "raindrop_1.html.part",
        "raindrop_2.html", "raindrop_3.html.part", "raindrop_1.sdr", "other.html" }
    local history, removed = {}, {}
    local old_lfs = package.loaded["libs/libkoreader-lfs"]
    local old_ffi = package.loaded["ffi/util"]
    local old_history = package.loaded["readhistory"]
    local old_remove = os.remove
    package.loaded["ffi/util"] = { realpath = function(path) return path end }
    package.loaded["readhistory"] = {
        removeItemByPath = function(_, path) history[#history + 1] = path end,
    }
    package.loaded["libs/libkoreader-lfs"] = {
        attributes = function(path, attribute)
            if path == cache_dir and attribute == "mode" then return "directory" end
            if files[path] then return "file" end
            return nil
        end,
        dir = function(path)
            equal(path, cache_dir, "cleanup directory")
            local index = 0
            return function()
                index = index + 1
                return names[index]
            end
        end,
    }
    os.remove = function(path)
        removed[#removed + 1] = path
        files[path] = nil
        return true
    end

    local ok, err = pcall(function()
        truthy(manager:isManagedReaderPath(cache_dir .. "/raindrop_1.html"), "managed html")
        truthy(manager:isManagedReaderPath(cache_dir .. "/raindrop_1.html.part"), "managed part")
        equal(manager:isManagedReaderPath(cache_dir .. "/raindrop_bad.html"), false, "invalid id")
        equal(manager:isManagedReaderPath("/tmp/gota_articles/raindrop_1.html"), false, "export")
        equal(manager:isManagedReaderPath(cache_dir .. "/raindrop_1.sdr"), false, "sidecar")

        local removed_count, warnings = manager:cleanupOrphanReaderFiles({ active })
        equal(removed_count, 3, "orphan entries")
        equal(#warnings, 0, "cleanup warnings")
        equal(files[active], true, "active document preserved")
        equal(files[cache_dir .. "/raindrop_1.sdr"], true, "sidecar preserved")
        equal(files[cache_dir .. "/other.html"], true, "foreign file preserved")
        equal(history[1], cache_dir .. "/raindrop_1.html", "history path")

        truthy(manager:cleanupManagedReaderPath(cache_dir .. "/raindrop_1.html"), "idempotent cleanup")
    end)
    os.remove = old_remove
    package.loaded["libs/libkoreader-lfs"] = old_lfs
    package.loaded["ffi/util"] = old_ffi
    package.loaded["readhistory"] = old_history
    if not ok then error(err, 0) end
end)

test("article reload forces metadata without downloading permanent HTML", function()
    local force_refresh
    local cache_calls = 0
    local api = {
        getRaindrop = function(_, id, force)
            equal(id, 9, "raindrop id")
            force_refresh = force
            return { item = { _id = id, cache = { status = "ready", size = 10 } } }
        end,
        getRaindropCache = function(_, id)
            equal(id, 9, "cache id")
            cache_calls = cache_calls + 1
            return "<html>ready</html>"
        end,
    }
    local manager = ArticleManager:new(api, {}, {}, {
        showProgress = noop,
        hideProgress = noop,
        notify = noop,
    })
    local reloaded
    manager:reloadArticle(9, function(item) reloaded = item end)
    equal(force_refresh, true, "force refresh")
    equal(cache_calls, 0, "cache calls")
    equal(reloaded.cache.text, nil, "deferred HTML")
end)

test("article loading detaches downloaded HTML from the API response cache", function()
    local list_item = {
        _id = 9,
        cache = { status = "ready", size = 10 },
    }
    local detail_item = {
        _id = 9,
        title = "Detail",
        cache = { status = "ready", size = 10 },
    }
    local detail_calls = 0
    local api = {
        getRaindrop = function()
            detail_calls = detail_calls + 1
            return { item = detail_item }
        end,
        getRaindropCache = function()
            return "<html>ready</html>"
        end,
    }
    local manager = ArticleManager:new(api, {}, {}, {
        showProgress = noop,
        hideProgress = noop,
        notify = noop,
    })
    local loaded = manager:loadFullArticle(list_item)
    loaded = manager:loadCacheContent(loaded)
    equal(detail_calls, 1, "detail calls")
    equal(loaded.title, "Detail", "detail title")
    equal(loaded.cache.text, "<html>ready</html>", "local HTML")
    equal(list_item.cache.text, nil, "list cache mutation")
    equal(detail_item.cache.text, nil, "detail cache mutation")
end)

local UIBuilder = require("gota_ui_builder")

test("nested collections flatten in stable parent-first order", function()
    local flattened = UIBuilder.flattenCollections({ items = {
        { _id = 1, title = "Root A" },
        { _id = 3, title = "Child", parent = { ["$id"] = 1 } },
        { _id = 2, title = "Root B" },
    } })
    equal(#flattened, 3, "collection count")
    equal(flattened[1].collection.title, "Root A")
    equal(flattened[1].depth, 0)
    equal(flattened[2].collection.title, "Child")
    equal(flattened[2].depth, 1)
    equal(flattened[3].collection.title, "Root B")
end)

test("collection structure follows group roots and descending child sort", function()
    local flattened = UIBuilder.flattenCollectionStructure({
        groups = {
            { _id = 2, title = "Later", sort = 20, collections = { 2 } },
            { _id = 1, title = "First", sort = 10, collections = { 1 } },
        },
        roots = { { _id = 1, title = "Root A" }, { _id = 2, title = "Root B" },
            { _id = 9, title = "Ungrouped" } },
        children = {
            { _id = 12, title = "Low", sort = 1, parent = { ["$id"] = 1 } },
            { _id = 11, title = "High", sort = 9, parent = { ["$id"] = 1 } },
        },
    }, {})
    equal(flattened[1].title, "First", "first group")
    equal(flattened[2].collection.title, "Root A", "first root")
    equal(flattened[3].collection.title, "High", "high child")
    equal(flattened[4].collection.title, "Low", "low child")
    equal(flattened[5].title, "Later", "second group")
    equal(flattened[#flattened].collection.title, "Ungrouped", "ungrouped root")
end)

test("collection destination mode expands remotely hidden groups", function()
    local structure = {
        groups = { { _id = 1, title = "Hidden", hidden = true, collections = { 10 } } },
        roots = { { _id = 10, title = "Destination" } }, children = {},
    }
    local collapsed = UIBuilder.flattenCollectionStructure(structure, {})
    equal(#collapsed, 1, "collapsed entries")
    local expanded = UIBuilder.flattenCollectionStructure(structure, {}, true)
    equal(expanded[2].collection.title, "Destination", "expanded destination")
end)

test("open pagination works without a documented total", function()
    local builder = UIBuilder:new()
    local items = {}
    local page_items = {}
    for index = 1, 25 do page_items[index] = { _id = index } end
    builder:addPagination(items, { items = page_items }, 0, 25, noop)
    local found_next, found_last = false, false
    for _, item in ipairs(items) do
        if item.text == "Raindrop: next page" then found_next = true end
        if item.text == "Raindrop: last page" then found_last = true end
    end
    equal(found_next, true, "next page")
    equal(found_last, false, "no last page")
end)

test("article rows are linear, descriptive, and carry stable identity", function()
    local builder = UIBuilder:new()
    local items = builder:buildRaindropItems({ items = {{
        _id = 42,
        title = "A\nlong title",
        domain = "example.test",
        excerpt = "first\nsecond",
        type = "article",
        important = true,
        note = "note",
        highlights = {{ text = "one" }},
        cache = { status = "ready" },
    }}}, noop)
    equal(items[1].text:find("\n", 1, true), nil, "no forced line break")
    contains(items[1].text, "A long title — example.test · first second", "linear content")
    contains(items[1].text, "Favorite · Note · 1 highlights · Web copy", "full statuses")
    equal(items[1].mandatory, "Art.", "type only")
    equal(items[1].gota_raindrop_id, "42", "stable identity")
end)

test("remote pagination is repeated above and below with zero-based callbacks", function()
    local builder = UIBuilder:new()
    local pages = {}
    local rows = {{ text = "row" }}
    local page = {}
    for i = 1, 25 do page[i] = {} end
    local subtitle = builder:addPagination(rows, { count = 200, items = page }, 4, 25,
        function(page) pages[#pages + 1] = page end)
    equal(rows[1].text, "Raindrop page 5 of 8", "top status")
    contains(subtitle, "101–125 of 200 articles", "range subtitle")
    local first, previous, next_page, last
    local next_count = 0
    for _, item in ipairs(rows) do
        if item.text == "Raindrop: first page" then first = item end
        if item.text == "Raindrop: previous page" then previous = item end
        if item.text == "Raindrop: next page" then
            next_page = item
            next_count = next_count + 1
        end
        if item.text == "Raindrop: last page" then last = item end
    end
    equal(next_count, 2, "top and bottom next")
    first.callback()
    previous.callback()
    next_page.callback()
    last.callback()
    equal(table.concat(pages, ","), "0,3,5,7", "remote indices")
end)

test("menu focus uses public item matching and tolerates absent IDs", function()
    local builder = UIBuilder:new()
    local menu = builder:createMenu("Articles", {{ gota_raindrop_id = "7" }}, {
        subtitle = "1–1 of 1 articles",
        focus_raindrop_id = 7,
        items_max_lines = 2,
        multilines_forced = true,
    })
    equal(menu.subtitle, "1–1 of 1 articles", "subtitle")
    equal(menu.items_max_lines, 2, "line limit")
    equal(menu.switch_call[3], 0, "public focus start")
    equal(menu.switch_call[4].gota_raindrop_id, "7", "focus match")
    local absent = builder:createMenu("Articles", {}, { focus_raindrop_id = 99 })
    equal(absent.switch_call[4].gota_raindrop_id, "99", "absent match remains safe")
end)

test("offline download action exists only for ready cache metadata", function()
    local builder = UIBuilder:new()
    local callback = noop
    local ready = builder:buildArticleMenu({ cache = { status = "ready" } }, true, {
        save_html = callback,
    })
    local unavailable = builder:buildArticleMenu({}, false, { save_html = callback })
    local ready_action, unavailable_action
    for _, item in ipairs(ready) do
        if item.text == "Download to read offline" then ready_action = item end
    end
    for _, item in ipairs(unavailable) do
        if item.text == "Download to read offline" then unavailable_action = item end
    end
    equal(ready_action.callback, callback, "direct callback")
    equal(unavailable_action, nil, "unavailable action")
end)

test("offline reading entry appears only with a downloaded copy", function()
    local builder = UIBuilder:new()
    local resume = noop
    local with_copy = builder:buildArticleMenu({ cache = { status = "ready" } }, true,
        { continue_reading = resume, save_html = noop }, { path = "/x.html", percent = 43 })
    equal(with_copy[1].text, "Continue reading (43%)", "entry text with progress")
    equal(with_copy[1].callback, resume, "entry callback")

    local without_copy = builder:buildArticleMenu({ cache = { status = "ready" } }, true,
        { continue_reading = resume, save_html = noop }, nil)
    for _, item in ipairs(without_copy) do
        equal(item.text ~= "Continue reading", true, "no entry without a copy")
    end

    -- Progress may be unavailable; the entry must still work.
    local no_progress = builder:buildArticleMenu({}, true,
        { continue_reading = resume, save_html = noop }, { path = "/x.html" })
    equal(no_progress[1].text, "Continue reading", "entry text without progress")
end)

test("offline reading does not depend on remote availability", function()
    local builder = UIBuilder:new()
    -- The file is already on disk, so it must stay readable even when Raindrop
    -- no longer serves the web copy or the account lost PRO.
    local menu = builder:buildArticleMenu({}, false,
        { continue_reading = noop, save_html = noop }, { path = "/x.html", percent = 7 })
    equal(menu[1].text, "Continue reading (7%)", "entry present without cache metadata")
    -- The download action still follows remote availability.
    for _, item in ipairs(menu) do
        equal(item.text ~= "Download to read offline", true, "no download action")
    end
end)

test("download action names the offline outcome", function()
    local builder = UIBuilder:new()
    local fresh = builder:buildArticleMenu({ cache = { status = "ready" } }, true,
        { save_html = noop }, nil)
    local update = builder:buildArticleMenu({ cache = { status = "ready" } }, true,
        { save_html = noop, continue_reading = noop }, { path = "/x.html" })
    local fresh_text, update_text
    for _, item in ipairs(fresh) do if item.text:find("offline") then fresh_text = item.text end end
    for _, item in ipairs(update) do if item.text:find("offline") then update_text = item.text end end
    equal(fresh_text, "Download to read offline", "first download")
    equal(update_text, "Update offline copy", "refresh an existing copy")
end)

test("active search summary covers scope, mode, and every operator", function()
    local summary = UIBuilder.buildActiveFilterSummary({
        term = "swift", tag = "reading", type = "article", match = "any",
        quick = { important = true, notag = true, file = true, reminder = true, cache_ready = true },
        more = { exclude_tag = "later", exclude_type = "video",
            created = ">2026-01", last_update = "<2026-08-15" },
    }, { collection_name = "Research", nested = true }, "-created")
    contains(summary, "Scope: Research + subcollections", "scope")
    contains(summary, "Sort: newest first", "sort")
    contains(summary, "Text: swift", "term")
    contains(summary, "Favorites", "favorite")
    contains(summary, "Web copy ready", "web copy")
    contains(summary, "Exclude tag: later", "exclusion")
    contains(summary, "Created: >2026-01", "created")
    contains(summary, "Match: any", "mode")
end)

test("article excerpts remain valid UTF-8 and only show ellipsis when truncated", function()
    local builder = UIBuilder:new()
    local short = builder:buildRaindropItems({ items = {
        { title = "Short", excerpt = "café 😀" },
    } }, noop)
    contains(short[1].text, "café 😀", "short excerpt")
    equal(short[1].text:sub(-3) == "...", false, "no short ellipsis")

    local long_excerpt = string.rep("😀", 51)
    local long = builder:buildRaindropItems({ items = {
        { title = "Long", excerpt = long_excerpt },
    } }, noop)
    equal(long[1].text:sub(-3), "...", "long ellipsis")
end)

test("notes export remains enabled without Raindrop PRO HTML", function()
    local builder = UIBuilder:new()
    local menu = builder:buildArticleMenu({ note = "local note" }, false, {})
    local export_item
    for _, item in ipairs(menu) do
        if item.text == "Export with notes & highlights" then export_item = item end
    end
    truthy(export_item, "export item")
    equal(export_item.enabled, true, "export enabled")
end)

test("ready cache keeps an explicit metadata reload after a bounded-download error", function()
    local menu = UIBuilder:new():buildArticleMenu(
        { cache = { status = "ready" } }, true, { reload = noop })
    local reload_item
    for _, item in ipairs(menu) do
        if item.text == "Reload article metadata" then reload_item = item end
    end
    truthy(reload_item and reload_item.callback, "reload action")
end)

local Dialogs = require("gota_dialogs")

test("debug information reports TLS limits without exposing token material", function()
    local viewer = Dialogs:new():showDebugInfo({
        token_status = "configured",
        settings_file = "/tmp/gota.lua",
        file_exists = true,
        file_size = 12,
        secret = "do-not-show",
        max_cache_memory_mib = 4,
        max_cache_file_mib = 32,
    }, "https://api.raindrop.io/rest/v1", {
        encrypted = true,
        peer_authenticated = false,
        hostname_verified = false,
    })
    equal(viewer.text:find("do-not-show", 1, true), nil, "secret hidden")
    contains(viewer.text, "TLS encryption: available", "encryption status")
    contains(viewer.text, "Remote TLS authentication: not available", "authentication limit")
end)

test("content viewer hands Gota actions to TextViewer.buttons_table", function()
    local rows = { { { text = "Close" }, { text = "Open in reader" } } }
    local ok, viewer = pcall(Dialogs.showContentViewer, Dialogs:new(), "T", "body", rows)
    truthy(ok, "viewer built: " .. tostring(viewer))
    equal(ok and viewer.buttons_table, rows, "actions reach TextViewer")
    equal(ok and viewer.buttons, nil, "ignored option is not used")
end)

test("token removal confirmation explains revocation and Cancel is inert", function()
    package.loaded["ui/widget/confirmbox"] = {
        new = function(_, options)
            options.cancel_callback = options.cancel_callback or noop
            return options
        end,
    }
    local removed = 0
    local dialog = Dialogs:new():confirmRemoveToken(function() removed = removed + 1 end)
    contains(dialog.text, "does not revoke", "remote revocation warning")
    dialog.cancel_callback()
    equal(removed, 0, "cancel")
end)

test("tag editing trims and de-duplicates Unicode tags case-insensitively", function()
    local tags = Dialogs.normalizeTagsInput("  Lectura  \nlectura\nCAFÉ\ncafé\n漢字\n\n")
    equal(#tags, 3, "tag count")
    equal(tags[1], "Lectura", "first spelling")
    equal(tags[2], "CAFÉ", "Unicode spelling")
    equal(tags[3], "漢字", "CJK tag")
end)

test("article information exposes documented e-reader metadata safely", function()
    local info = ContentProcessor:new():formatArticleInfo({
        title = "Metadata", important = true, broken = true,
        lastUpdate = "2026-08-15T12:34:56.000Z",
        reminder = { data = "2026-08-16T10:00:00.000Z" },
        file = { name = "book.epub", type = "application/epub+zip", size = 0 },
        creatorRef = { fullName = "Reader" },
        cache = { status = "ready", created = "2026-08-14T01:02:03.000Z" },
    })
    contains(info, "Warning: this link is marked as broken", "broken")
    contains(info, "Favorite: Yes", "favorite")
    contains(info, "Updated: 2026-08-15 12:34:56", "updated")
    contains(info, "Reminder: 2026-08-16 10:00:00", "reminder")
    contains(info, "File: book.epub", "file")
    contains(info, "File size: 0 B", "zero size")
    contains(info, "Permanent copy created: 2026-08-14 01:02:03", "cache date")
end)

test("settings normalize manipulated paths and unsupported sort values", function()
    local stored = {
        token = "secret",
        download_path = "/outside/data",
        sort_order = "score",
    }
    local saved = {}
    local fail_flush = false
    package.loaded["luasettings"] = {
        open = function()
            return {
                readSetting = function(_, key) return stored[key] end,
                saveSetting = function(_, key, value) saved[key] = value end,
                flush = function()
                    if fail_flush then error("simulated flush failure") end
                    for key, value in pairs(saved) do stored[key] = value end
                end,
            }
        end,
    }
    package.loaded["libs/libkoreader-lfs"] = {
        attributes = function(path, attribute)
            if path == "/tmp" and attribute == "mode" then return "directory" end
            return nil
        end,
    }
    package.loaded["gota_settings"] = nil
    local Settings = require("gota_settings")
    local settings = Settings:new()
    equal(settings:getDownloadPath(), "gota_articles", "absolute path fallback")
    equal(settings:getSortOrder(), "-created", "invalid sort fallback")
    equal(settings:setDownloadPath("articles\\raindrop"), "articles/raindrop", "nested path")
    equal(settings:setDownloadPath("articles/long reads"), "articles/long reads", "spaces preserved")
    local rejected_path, rejected_error = settings:setDownloadPath("../outside")
    equal(rejected_path, nil, "traversal rejected")
    contains(rejected_error, "cannot contain '..'", "traversal reason")
    equal(settings:getDownloadPath(), "articles/long reads", "invalid input does not replace current path")
    equal(settings:setDownloadPath("articles/./inside"), nil, "dot segment rejected")
    equal(settings:setDownloadPath("articles\\reader:notes"), "articles/reader_notes",
        "sanitizer result returned")
    settings:setDownloadPath("articles/raindrop")
    settings:setSortOrder("title")
    truthy(settings:save(), "settings save")
    equal(saved.download_path, "articles/raindrop", "saved path")
    equal(saved.sort_order, "title", "saved sort")
    settings:setSortOrder("score")
    equal(settings:getSortOrder(), "-created", "rejected search-only sort")
    settings:setSortOrder("domain")
    equal(settings:getSortOrder(), "domain", "domain sort")
    equal(settings:getMaxCacheMemoryBytes(), 16 * 1024 * 1024, "memory default")
    equal(settings:getMaxCacheFileBytes(), 128 * 1024 * 1024, "file default")
    equal(settings:setMaxCacheMemoryBytes(64 * 1024 * 1024),
        64 * 1024 * 1024, "modern memory preset")
    equal(settings:setMaxCacheFileBytes(512 * 1024 * 1024),
        512 * 1024 * 1024, "modern file preset")
    equal(settings:setMaxCacheMemoryBytes(3 * 1024 * 1024), nil, "invalid memory preset")
    truthy(settings:clearToken(), "clear token")
    equal(settings:getToken(), "", "cleared token")
    equal(saved.token, "", "saved empty token")
    settings:setToken("restored-secret")
    fail_flush = true
    local cleared, clear_error = settings:clearToken()
    equal(cleared, false, "failed clear")
    contains(clear_error, "simulated flush failure", "clear error")
    equal(settings:getToken(), "restored-secret", "token restored in memory")
    fail_flush = false

    package.loaded["ffi/util"] = {
        realpath = function(path)
            if path == "/tmp" then return "/tmp" end
            if path == "/tmp/link" then return "/outside" end
            return nil
        end,
    }
    settings:setDownloadPath("link/folder")
    equal(settings:getFullDownloadPath(), "/tmp/gota_articles/", "symlink escape fallback")
    package.loaded["ffi/util"].realpath = function(path)
        if path == "/tmp" then return "/tmp" end
        return "/outside"
    end
    equal(settings:getFullDownloadPath(), nil, "unsafe default directory is rejected too")
end)

-- A LuaSettings double backed by one simulated file: open() reads the file,
-- flush() writes the instance's data unless the write is made to fail
-- silently, as util.writeToFile does when io.open fails.
local function simulatedSettingsFile(initial)
    local control = { file = {}, silent_failure = false }
    for key, value in pairs(initial or {}) do control.file[key] = value end
    control.module = { open = function()
        local data = {}
        for key, value in pairs(control.file) do data[key] = value end
        return {
            readSetting = function(_, key) return data[key] end,
            saveSetting = function(_, key, value) data[key] = value end,
            flush = function(self)
                if control.silent_failure then return self end
                control.file = {}
                for key, value in pairs(data) do control.file[key] = value end
                return self
            end,
        }
    end }
    return control
end

local function withSimulatedSettings(initial, body)
    local control = simulatedSettingsFile(initial)
    local previous = package.loaded["luasettings"]
    package.loaded["luasettings"] = control.module
    local ok, failure = pcall(function() body(dofile("gota_settings.lua"), control) end)
    package.loaded["luasettings"] = previous
    if not ok then error(failure, 0) end
end

test("a stale Settings instance cannot roll back newer preferences", function()
    withSimulatedSettings({ download_path = "old", sort_order = "title" }, function(Settings, control)
        local reader_instance, manager_instance = Settings:new(), Settings:new()
        manager_instance:setDownloadPath("new")
        manager_instance:setSortOrder("domain")
        truthy(manager_instance:save(), "newer preferences saved")
        equal(reader_instance:getDownloadPath(), "new", "stale instance sees the current folder")
        reader_instance:setMaxCacheFileBytes(256 * 1024 * 1024)
        truthy(reader_instance:save(), "stale instance saves")
        equal(control.file.download_path, "new", "folder not rolled back")
        equal(control.file.sort_order, "domain", "sort not rolled back")
        equal(control.file.max_cache_file_bytes, 256 * 1024 * 1024, "limit saved")
    end)
end)

test("save reports failure when the settings file was not written", function()
    withSimulatedSettings({}, function(Settings, control)
        local settings = Settings:new()
        settings:setSortOrder("title")
        control.silent_failure = true
        local saved, save_error = settings:save()
        equal(saved, false, "silent write failure detected")
        truthy(save_error, "reason reported")
        control.silent_failure = false
        truthy(settings:save(), "a later successful write is reported")
    end)
end)


local reader_calls = {}
local ReaderUI = {}
local UIManager = require("ui/uimanager")
package.loaded["document/documentregistry"] = {
    getProvider = function(_, file, include_aux)
        equal(include_aux, nil, "auxiliary provider mode")
        return { provider_name = "CRE" }, false
    end,
}
package.loaded["ui/widget/infomessage"] = {
    new = function(_, options) return options end,
}
package.loaded["apps/reader/readerui"] = ReaderUI
package.loaded["libs/libkoreader-lfs"] = {
    attributes = function() return "file" end,
}
package.loaded["gota_reader"] = nil
local GotaReader = require("gota_reader")

test("ReaderUI open uses the current positional signature", function()
    GotaReader:reset()
    ReaderUI.instance = nil
    ReaderUI.showReader = function(self, file, provider, seamless, forced, after_open)
        reader_calls.show = { file, provider, seamless, forced, after_open }
        self.instance = {
            document = { file = file },
            onHome = function() reader_calls.home = true end,
        }
        after_open()
    end
    local returned = false
    local previous_loader = package.loaded["pluginloader"]
    package.loaded["pluginloader"] = { getPluginInstance = function()
        return { resumeFromReader = function() returned = true end }
    end }
    truthy(GotaReader:show({
        path = "/tmp/article.html",
        return_target = { view = "offline_library" },
    }), "reader open")
    equal(reader_calls.show[1], "/tmp/article.html", "file argument")
    equal(reader_calls.show[3], nil, "seamless argument")
    equal(reader_calls.show[4], false, "forced-provider argument")
    equal(type(reader_calls.show[5]), "function", "after-open argument")
    equal(GotaReader:canReturn(), true, "return availability")
    equal(GotaReader:onReturn(), true, "return action")
    equal(reader_calls.home, true, "ReaderUI:onHome")
    package.loaded["pluginloader"] = previous_loader
    equal(returned, true, "active instance resumed")
end)

test("ReaderUI switch uses the current positional signature", function()
    GotaReader:reset()
    local instance = {
        document = { file = "/tmp/old.html" },
        switchDocument = function(self, file, seamless, after_open, provider, forced)
            reader_calls.switch = { file, seamless, after_open, provider, forced }
            self.document.file = file
            after_open()
        end,
    }
    ReaderUI.instance = instance
    truthy(GotaReader:show({ path = "/tmp/article.html", return_target = { view = "offline_library" } }))
    equal(reader_calls.switch[1], "/tmp/article.html", "file argument")
    equal(reader_calls.switch[2], nil, "seamless argument")
    equal(type(reader_calls.switch[3]), "function", "after-open argument")
    equal(reader_calls.switch[5], false, "forced-provider argument")
end)

test("ReaderUI provider failure leaves Gota navigation open", function()
    GotaReader:reset()
    ReaderUI.instance = nil
    local registry = package.loaded["document/documentregistry"]
    local original_get_provider = registry.getProvider
    registry.getProvider = function() return nil end
    local closed = false
    local opened = GotaReader:show({
        path = "/tmp/article.html",
        before_open_callback = function() closed = true end,
        return_target = { view = "offline_library" },
    })
    registry.getProvider = original_get_provider
    equal(opened, false, "reader result")
    equal(closed, false, "navigation close")
end)

-- Doubles for the pre-render stage. ReaderUI is never instantiated: the
-- contract under test is which fields Gota reads and which it must not touch.
local function styleReaderDouble(path, options)
    options = options or {}
    local calls = { style = {} }
    local document = {
        file = path,
        default_css = "./data/fallback.css",
        setStyleSheet = function(_, base, appended)
            calls.style[#calls.style + 1] = { base = base, appended = appended }
        end,
        setEmbeddedStyleSheet = function()
            error("normalization must not change embedded style settings")
        end,
    }
    if options.no_style_api then
        document.setStyleSheet = nil
    elseif options.throwing_style then
        document.setStyleSheet = function() error("crengine failure") end
    end
    return {
        document = document,
        typeset = options.typeset ~= false
            and { css = options.base_css or "./data/epub.css" } or nil,
        styletweak = options.styletweak,
    }, calls
end

-- Arms the singleton through the public entry point instead of writing fields.
local function armGotaReader(path, normalize, defer_after_open)
    local pending
    GotaReader:reset()
    ReaderUI.instance = nil
    ReaderUI.showReader = function(self, file, _, _, _, after_open)
        self.instance = { document = { file = file } }
        if defer_after_open then pending = after_open else after_open() end
    end
    local opened = GotaReader:show({
        path = path,
        normalize_styles = normalize,
        return_target = { view = "offline_library" },
    })
    return opened, pending
end

test("GotaReader applies normalization to the pending matching path", function()
    truthy(armGotaReader("/tmp/article.html", true), "reader open")
    equal(GotaReader:shouldNormalize("/tmp/article.html"), true, "pending normalization")

    local reader_ui, calls = styleReaderDouble("/tmp/article.html", {
        styletweak = {
            enabled = true,
            getCssText = function() return "p { -gota-user-marker: 1; }" end,
            isTweakEnabled = function() return false, false end,
        },
    })
    equal(GotaReader:applyStyleNormalization(reader_ui), true, "normalization applied")
    equal(#calls.style, 1, "single stylesheet call")
    contains(calls.style[1].appended, "h4, h5, h6 { font-size: 1.1rem !important; }",
        "bounded heading scale")
    contains(calls.style[1].appended, "-gota-user-marker", "user tweaks appended last")
end)

test("GotaReader keeps the current base stylesheet", function()
    armGotaReader("/tmp/article.html", true)
    local reader_ui, calls = styleReaderDouble("/tmp/article.html",
        { base_css = "./data/html5.css" })
    equal(GotaReader:applyStyleNormalization(reader_ui), true, "normalization applied")
    equal(calls.style[1].base, "./data/html5.css", "user-selected base sheet reused")

    -- default_css is only a fallback for a ReaderTypeset without a sheet.
    local fallback_ui, fallback_calls = styleReaderDouble("/tmp/article.html",
        { typeset = false })
    equal(GotaReader:applyStyleNormalization(fallback_ui), true, "fallback applied")
    equal(fallback_calls.style[1].base, "./data/fallback.css", "document default sheet")
end)

test("GotaReader does not change embedded stylesheet settings", function()
    armGotaReader("/tmp/article.html", true)
    local reader_ui, calls = styleReaderDouble("/tmp/article.html")
    local original_open, original_remove, original_rename = io.open, os.remove, os.rename
    io.open = function() error("normalization must not open files") end
    os.remove = function() error("normalization must not remove files") end
    os.rename = function() error("normalization must not rename files") end
    local ok, applied = pcall(GotaReader.applyStyleNormalization, GotaReader, reader_ui)
    io.open, os.remove, os.rename = original_open, original_remove, original_rename
    truthy(ok, "no filesystem access during normalization")
    equal(applied, true, "normalization applied")
    equal(#calls.style, 1, "stylesheet installed once")
end)

test("GotaReader ignores unrelated documents", function()
    armGotaReader("/tmp/article.html", true)
    local other_ui, other_calls = styleReaderDouble("/tmp/library-book.epub")
    local applied, reason = GotaReader:applyStyleNormalization(other_ui)
    equal(applied, false, "unrelated document result")
    contains(reason, "not the pending", "unrelated document reason")
    equal(#other_calls.style, 0, "no stylesheet call")

    -- Opening a Gota path without the explicit request stays untouched.
    armGotaReader("/tmp/article.html", nil)
    equal(GotaReader:shouldNormalize("/tmp/article.html"), false, "opt-in required")
    local plain_ui, plain_calls = styleReaderDouble("/tmp/article.html")
    equal(GotaReader:applyStyleNormalization(plain_ui), false, "no normalization")
    equal(#plain_calls.style, 0, "no stylesheet call")

    -- The next owner showing another document retires the pending request.
    armGotaReader("/tmp/article.html", true)
    local previous_instance = ReaderUI.instance
    ReaderUI.instance = nil
    GotaReader:onOwnerInit(nil)
    ReaderUI.instance = previous_instance
    equal(GotaReader:shouldNormalize("/tmp/article.html"), false, "cleared when the reader is gone")
end)

test("ReaderUI document identity gates destructive refreshes", function()
    local previous = ReaderUI.instance
    ReaderUI.instance = nil
    equal(GotaReader:isDocumentOpen("/tmp/a.html"), false, "no reader open")
    ReaderUI.instance = { document = { file = "/tmp/a.html" } }
    equal(GotaReader:isDocumentOpen("/tmp/a.html"), true, "same document")
    equal(GotaReader:isDocumentOpen("/tmp/b.html"), false, "different document")
    equal(GotaReader:isDocumentOpen(nil), false, "no path")
    equal(GotaReader:isDocumentOpen(""), false, "empty path")
    ReaderUI.instance = { document = nil }
    equal(GotaReader:isDocumentOpen("/tmp/a.html"), false, "reader without a document")
    ReaderUI.instance = previous
end)

test("GotaReader contains missing or throwing CREngine style APIs", function()
    armGotaReader("/tmp/article.html", true)
    local applied, reason = GotaReader:applyStyleNormalization(
        styleReaderDouble("/tmp/article.html", { no_style_api = true }))
    equal(applied, nil, "missing API result")
    contains(reason, "stylesheet API is unavailable", "missing API reason")

    applied, reason = GotaReader:applyStyleNormalization(
        styleReaderDouble("/tmp/article.html", { throwing_style = true }))
    equal(applied, nil, "throwing API result")
    contains(reason, "crengine failure", "throwing API reason")

    local bare_ui = styleReaderDouble("/tmp/article.html", { typeset = false })
    bare_ui.document.default_css = nil
    applied, reason = GotaReader:applyStyleNormalization(bare_ui)
    equal(applied, nil, "missing base sheet result")
    contains(reason, "base stylesheet is unavailable", "missing base sheet reason")

    -- A failing tweak lookup still installs Gota's own policy.
    local tweak_ui, tweak_calls = styleReaderDouble("/tmp/article.html", {
        styletweak = {
            enabled = true,
            getCssText = function() error("no tweak text") end,
            isTweakEnabled = function() error("no tweak table") end,
        },
    })
    equal(GotaReader:applyStyleNormalization(tweak_ui), true, "applied without user CSS")
    contains(tweak_calls.style[1].appended, "1.6rem", "Gota policy present")
end)

test("an active KOReader size tweak keeps Gota from adding a second policy", function()
    armGotaReader("/tmp/article.html", true)
    local reader_ui, calls = styleReaderDouble("/tmp/article.html", {
        styletweak = {
            enabled = true,
            getCssText = function() return "* { font-size: inherit !important; }" end,
            isTweakEnabled = function(_, id) return id == "font_size_all_inherit", true end,
        },
    })
    equal(GotaReader:applyStyleNormalization(reader_ui), true, "normalization applied")
    local appended = calls.style[1].appended
    equal(appended:find("1.6rem", 1, true), nil, "no Gota heading scale")
    contains(appended, "display: none !important", "cleanup still applied")
    contains(appended, "font-size: inherit !important", "user tweak preserved")
end)

test("plugin init registers Dispatcher actions and settings ownership", function()
    local actions = {}
    package.loaded["dispatcher"] = {
        registerAction = function(_, name, definition) actions[name] = definition end,
    }
    package.loaded["ui/widget/notification"] = { notify = noop }
    package.loaded["ui/network/manager"] = { runWhenOnline = function(_, callback) callback() end }
    package.loaded["ui/widget/container/widgetcontainer"] = {
        extend = function(_, definition) return definition end,
    }
    package.loaded["gota_settings"] = {
        new = function()
            return {
                getSettingsPath = function() return "/settings/gota.lua" end,
                isTokenValid = function() return true end,
            }
        end,
    }
    package.loaded["gota_api"] = { new = function() return {} end }
    package.loaded["gota_content_processor"] = { new = function() return {} end }
    package.loaded["gota_dialogs"] = { new = function() return {} end }
    package.loaded["gota_article_manager"] = {
        new = function()
            return {
                setSettings = noop,
                cleanupOrphanReaderFiles = function() return 0, {} end,
            }
        end,
    }
    package.loaded["main"] = nil

    local Gota = require("main")
    local registered
    Gota.ui = { menu = { registerToMainMenu = function(_, plugin) registered = plugin end } }
    Gota:init()
    equal(registered, Gota, "menu registration")
    equal(Gota.settings_file, "/settings/gota.lua", "settings path")
    equal(Gota.version, "2.3.0", "plugin version")
    truthy(actions.gota_show_articles, "all articles action")
    truthy(actions.gota_search, "search action")
    truthy(actions.gota_collections, "collections action")

    local menu = {}
    Gota:addToMainMenu(menu)
    equal(menu.gota.sorting_hint, nil, "legacy top-level menu placement")
end)

test("plugin init releases a finished reader request before cleaning the cache", function()
    local keep
    package.loaded["gota_article_manager"] = { new = function()
        return {
            setSettings = noop,
            cleanupOrphanReaderFiles = function(_, paths) keep = paths; return 0, {} end,
        }
    end }
    package.loaded["main"] = nil
    local Gota = require("main")
    local previous_instance = ReaderUI.instance
    -- Native reload: the new ReaderUI owner shows the requested article.
    armGotaReader("/tmp/raindrop_7.html", true)
    ReaderUI.instance = nil
    Gota.ui = { document = { file = "/tmp/raindrop_7.html" }, menu = { registerToMainMenu = noop } }
    Gota:init()
    equal(GotaReader.current_path, "/tmp/raindrop_7.html", "reload keeps the request")
    equal(keep and keep[1], "/tmp/raindrop_7.html", "own document kept")
    -- Home: the FileManager owner has no document and the reader is gone.
    -- PluginLoader names the instance after its folder, not main.lua's name.
    Gota.ui = { menu = { registerToMainMenu = noop } }
    local declared_name = Gota.name
    Gota.name = "raindrop"
    Gota:init()
    Gota.name = declared_name
    equal(GotaReader.current_path, nil, "request released")
    equal(keep and #keep, 0, "nothing protected once the reader is gone")
    equal(GotaReader.plugin_name, "raindrop", "registered name used for the return")
    GotaReader:setPluginName(nil)
    ReaderUI.instance = previous_instance
end)

test("a failed sort or limit save restores the previous preference", function()
    withSimulatedSettings({ sort_order = "title" }, function(Settings, control)
        local Gota = require("main")
        local notices, buttons = {}, {}
        local settings = Settings:new()
        package.loaded["ui/widget/buttondialog"] = { new = function(_, options)
            for _, row in ipairs(options.buttons) do
                for _, button in ipairs(row) do buttons[#buttons + 1] = button end
            end
            return options
        end }
        local fake = setmetatable({ settings = settings, widgets = {},
            notify = function(_, text) notices[#notices + 1] = text end,
            toast = function() end }, { __index = Gota })
        control.silent_failure = true
        Gota.showSortPicker(fake)
        for _, button in ipairs(buttons) do
            if tostring(button.text):find("^Domain") then
                button.callback(); break
            end
        end
        equal(settings:getSortOrder(), "title", "sort restored after failed save")
        buttons = {}
        Gota.showCacheLimitPicker(fake)
        buttons[#buttons - 1].callback() -- file limit 512 MiB
        equal(settings:getMaxCacheFileBytes(), 128 * 1024 * 1024, "limit restored after failed save")
        truthy(#notices >= 2, "both failures reported")
    end)
end)

test("PreRenderDocument applies styles before the after-open state", function()
    local Gota = require("main")
    local opened, pending_after_open = armGotaReader("/tmp/article.html", true, true)
    truthy(opened, "reader open")
    -- ReaderUI emits PreRenderDocument before the after-open callback runs.
    equal(GotaReader.is_showing, false, "document not opened yet")

    local reader_ui, calls = styleReaderDouble("/tmp/article.html")
    Gota.onPreRenderDocument({ ui = reader_ui })
    equal(#calls.style, 1, "stylesheet installed before the first render")
    equal(calls.style[1].base, "./data/epub.css", "base sheet preserved")

    pending_after_open()
    equal(GotaReader.is_showing, true, "after-open state")
    equal(#calls.style, 1, "no second stylesheet call after opening")

    -- Books opened outside Gota, and incomplete UI states, stay inert.
    local other_ui, other_calls = styleReaderDouble("/tmp/library-book.epub")
    Gota.onPreRenderDocument({ ui = other_ui })
    equal(#other_calls.style, 0, "unrelated document untouched")
    Gota.onPreRenderDocument({})
    Gota.onPreRenderDocument({ ui = {} })
    Gota.onPreRenderDocument({ ui = { document = {} } })
end)

test("PreRenderDocument checks the pending path before reaching the reader", function()
    local Gota = require("main")
    armGotaReader("/tmp/article.html", true, true)
    -- Spy on the collaborator: asserting only that no stylesheet was installed
    -- would be satisfied by applyStyleNormalization's own internal guard, and
    -- would still pass with main.lua's guard deleted entirely.
    local original = GotaReader.applyStyleNormalization
    local calls = 0
    GotaReader.applyStyleNormalization = function(self, ui)
        calls = calls + 1
        return original(self, ui)
    end
    Gota.onPreRenderDocument({ ui = styleReaderDouble("/tmp/library-book.epub") })
    equal(calls, 0, "unrelated document never reaches the stylesheet stage")
    Gota.onPreRenderDocument({ ui = styleReaderDouble("/tmp/article.html") })
    equal(calls, 1, "the pending document does")
    GotaReader.applyStyleNormalization = original
end)

test("source contexts preserve page and copied search criteria", function()
    local Gota = require("main")
    local captured
    local fake = {
        showRaindrops = function(_, id, name, page, focus)
            captured = { id = id, name = name, page = page, focus = focus }
        end,
        searchRaindrops = function(_, term, page, filters, context, focus)
            captured = { term = term, page = page, filters = filters, context = context, focus = focus }
        end,
    }
    local collection = Gota.buildCollectionSourceContext(fake, 4, "Inbox", 2)
    collection.reload(19)
    equal(captured.page, 2, "collection page")
    equal(captured.focus, 19, "collection focus")

    local filters = { tag = "original" }
    local context = { collection_id = 4, nested = true }
    local search = Gota.buildSearchSourceContext(fake, "term", 3, filters, context)
    filters.tag = "mutated"
    context.collection_id = 99
    search.reload(21)
    equal(captured.filters.tag, "original", "copied filter")
    equal(captured.context.collection_id, 4, "copied scope")
    equal(captured.page, 3, "search page")
end)

test("confirmed token removal clears API cache and closes authenticated navigation", function()
    local Gota = require("main")
    local cache_clears, closes, notice = 0, 0
    local fake = {
        widgets = {},
        dialogs = { confirmRemoveToken = function(_, callback) callback() return {} end },
        settings = { clearToken = function() return true end },
        api = { clearCache = function() cache_clears = cache_clears + 1 end },
        closeAllWidgets = function() closes = closes + 1 end,
        notify = function(_, text) notice = text end,
    }
    Gota.confirmRemoveToken(fake)
    equal(cache_clears, 1, "cache cleared")
    equal(closes, 1, "authenticated widgets closed")
    equal(notice, "Local access token removed", "success notice")
end)

test("advanced search state survives reopening only in the plugin session", function()
    local Gota = require("main")
    local seen_initial
    local fake = {
        api = { getFilters = function() return { tags = {}, types = {} } end },
        settings = { getSortOrder = function() return "-created" end },
        ui_builder = { buildActiveFilterSummary = UIBuilder.buildActiveFilterSummary },
        dialogs = { showAdvancedSearchDialog = function(_, _, initial, callbacks)
            seen_initial = initial
            callbacks.on_state_change({
                term = "saved in memory", tag = "", type = "", quick = {}, match = "all", more = {},
            })
            return {}
        end },
        widgets = {},
        showProgress = noop,
        hideProgress = noop,
        notify = noop,
    }
    Gota.showAdvancedSearchDialog(fake, {})
    equal(seen_initial.term, "", "first opening")
    Gota.showAdvancedSearchDialog(fake, {})
    equal(seen_initial.term, "saved in memory", "session state")
end)

test("successful mutation reloads source once while failure preserves detail", function()
    local Gota = require("main")
    local reload_count, reload_id, closed, notified = 0, nil, 0, 0
    local fake = {
        api = { updateRaindrop = function() return { item = { _id = 77 } } end },
        article_manager = { adoptFullArticle = function(_, item) return item end },
        showProgress = noop,
        hideProgress = noop,
        toast = noop,
        notify = function() notified = notified + 1 end,
        closeWidget = function(_, name) if name == "article_menu" then closed = closed + 1 end end,
        showRaindropContent = function() error("detail should not reopen") end,
    }
    local source = { reload = function(id) reload_count, reload_id = reload_count + 1, id end }
    truthy(Gota.updateCurrentRaindrop(fake, { _id = 77 }, { important = true }, "updated",
        nil, source), "mutation")
    equal(reload_count, 1, "single reload")
    equal(reload_id, 77, "updated focus")
    equal(closed, 1, "detail closed")

    fake.api.updateRaindrop = function() return nil, "offline" end
    equal(Gota.updateCurrentRaindrop(fake, { _id = 77 }, { important = false }, "updated",
        nil, source), false, "failed mutation")
    equal(reload_count, 1, "no failed reload")
    equal(closed, 1, "detail kept on failure")
    equal(notified, 1, "failure notice")
end)

test("Trash closes stale navigation and reloads without reopening the item", function()
    local Gota = require("main")
    local reload_called, reload_id = false, "not-called"
    local closed = {}
    local fake = {
        dialogs = { confirmMoveToTrash = function(_, _, callback) callback() end },
        api = { trashRaindrop = function() return { result = true } end },
        showProgress = noop,
        hideProgress = noop,
        toast = noop,
        notify = noop,
        closeWidget = function(_, name) closed[name] = true end,
    }
    Gota.confirmTrashRaindrop(fake, { _id = 9, title = "Item", collection = { ["$id"] = 4 } },
        4, { reload = function(id) reload_called, reload_id = true, id end })
    equal(reload_called, true, "source reloaded")
    equal(reload_id, nil, "no deleted focus")
    equal(closed.article_menu, true, "detail closed")
    equal(closed.collections_menu, true, "collection counts closed")
    equal(closed.collection_actions_menu, true, "collection actions closed")
end)

test("saved-file result uses one shared action entry point", function()
    local Gota = require("main")
    local shown
    local fake = { showSavedFileActions = function(_, filename) shown = filename end }
    equal(Gota.handleSavedFile(fake, nil), false, "cancelled save")
    truthy(Gota.handleSavedFile(fake, "/tmp/articles/item.html"), "successful save")
    equal(shown, "/tmp/articles/item.html", "shared filename")
end)

local function savedFileDialog(fake, filename, options)
    local Gota = require("main")
    package.loaded["ui/widget/buttondialog"] = { new = function(_, opts) return opts end }
    Gota.showSavedFileActions(fake, filename, options)
    local buttons = {}
    for _, row in ipairs(fake.widgets.saved_file_dialog.buttons) do
        for _, button in ipairs(row) do buttons[button.text] = button end
    end
    return buttons
end

test("reading a saved file keeps a way back into Gota", function()
    local opened, torn_down = nil, false
    local fake = {
        widgets = {}, closeWidget = noop,
        closeAllWidgets = function() torn_down = true end,
        article_manager = { openSavedFile = function(_, path, opts) opened = { path, opts } end },
    }
    local target = { view = "article", raindrop = { _id = 7 } }
    local buttons = savedFileDialog(fake, "/tmp/articles/7_Item.html",
        { on_return = function() end, return_target = target })
    truthy(buttons["Read now"], "read-now button present")
    buttons["Read now"].callback()
    equal(opened[1], "/tmp/articles/7_Item.html", "opens the file that was just saved")
    -- Without a return target GotaReader:canReturn() is false and the
    -- "Back to Gota" entry never appears, stranding the user.
    equal(opened[2].return_target, target, "return path provided")
    equal(opened[2].on_return_callback, nil, "no closure over this instance")
    -- Teardown must be deferred to before_open_callback, which GotaReader only
    -- runs once the file and provider checks pass.
    equal(torn_down, false, "UI not destroyed before the reader accepts the file")
    equal(type(opened[2].before_open_callback), "function", "teardown deferred")
    opened[2].before_open_callback()
    equal(torn_down, true, "teardown runs through the reader")
end)

test("staying in Gota after a download refreshes the article screen", function()
    local refreshed = 0
    local fake = {
        widgets = {}, closeWidget = noop, closeAllWidgets = noop,
        article_manager = { openSavedFile = noop },
    }
    local buttons = savedFileDialog(fake, "/tmp/articles/7_Item.html",
        { on_return = function() refreshed = refreshed + 1 end })
    buttons["Stay in Gota"].callback()
    -- Otherwise the menu keeps offering "Download to read offline" and never
    -- shows "Continue reading" until the user leaves and re-enters.
    equal(refreshed, 1, "menu rebuilt so the offline entry appears")
end)

test("annotated exports are read without publisher style normalization", function()
    local opened
    local fake = {
        widgets = {}, closeWidget = noop, closeAllWidgets = noop,
        article_manager = { openSavedFile = function(_, _, opts) opened = opts end },
    }
    -- Gota authors this HTML with its own tuned stylesheet; the normalization
    -- policy exists for third-party publisher CSS and would flatten it.
    local buttons = savedFileDialog(fake, "/tmp/articles/7_Item_notes.html",
        { normalize_styles = false })
    buttons["Read now"].callback()
    equal(opened.normalize_styles, false, "Gota-authored export left alone")

    local remote = savedFileDialog(fake, "/tmp/articles/7_Item.html",
        { normalize_styles = true })
    remote["Read now"].callback()
    equal(opened.normalize_styles, true, "remote web copy normalized")
end)

test("article detail passes the offline state to the menu", function()
    local Gota = require("main")
    local received
    local raindrop = { _id = 7, title = "Item", cache = { status = "ready" } }
    local fake = {
        widgets = {}, closeWidget = noop, notify = noop, toast = noop,
        settings = { isTokenValid = function() return true end },
        article_manager = {
            loadFullArticle = function(_, rd) return rd, nil end,
            getCacheState = function() return { metadata_available = true } end,
            getOfflineState = function() return { path = "/tmp/e/7_Item.html", percent = 43 } end,
        },
        content_processor = {},
        ui_builder = {
            buildArticleMenu = function(_, _, _, _, offline_state)
                received = offline_state
                return {}
            end,
            createMenu = function() return {} end,
        },
    }
    Gota.showRaindropContent(fake, raindrop)
    equal(received and received.percent, 43, "offline state reaches the menu builder")
end)

test("collection screen reads documented nested user statistics counts", function()
    local Gota = require("main")
    local rendered
    local fake = {
        widgets = {}, collapsed_collection_groups = {},
        closeWidget = noop, notify = noop,
        ui_builder = {
            buildCollectionItems = function() return {} end,
            createMenu = function(_, title, items)
                rendered = { title = title, item_table = items }
                return rendered
            end,
        },
    }
    Gota.renderCollections(fake, { roots = {}, children = {}, groups = {}, warnings = {} }, {
        items = { { _id = 0, count = 10 }, { _id = -1, count = 1 }, { _id = -99, count = 4 } },
        meta = { broken = { count = 3 }, duplicates = { count = 2 } },
    })
    equal(rendered.item_table[1].text, "All articles (10)", "All count")
    equal(rendered.item_table[2].text, "Unsorted (inbox) (1)", "Unsorted count")
    local combined = ""
    for _, item in ipairs(rendered.item_table) do combined = combined .. tostring(item.text) .. "\n" end
    contains(combined, "Broken links: 3", "broken count")
    contains(combined, "Duplicate links: 2", "duplicate count")
    contains(combined, "Trash (4)", "Trash count")
end)

dofile("tests/audit.lua")(test, equal, truthy, contains, API, ContentProcessor, UIBuilder, Dialogs)
for _, path in ipairs({ "tests/api_hardening.lua", "tests/reading_localization.lua",
    "tests/offline_library.lua", "tests/operations.lua", "tests/navigation.lua",
    "tests/reader_lifecycle.lua" }) do
    dofile(path)(test, equal, truthy, contains)
end

io.write(string.format("1..%d\n", total))
if failed > 0 then
    io.write(string.format("%d test(s) failed\n", failed))
    os.exit(1)
end
io.write(string.format("%d tests passed\n", total))
